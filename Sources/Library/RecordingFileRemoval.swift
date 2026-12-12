import Darwin
import Foundation
import OSLog

/// One pass under the library's lock. Neither a pending removal nor a directory
/// entry is proof that the file is still unreferenced.
nonisolated final class RecordingFileRemoval {
    private let database: SQLiteDatabase
    private let location: LibraryLocation
    private let logger = Logger(subsystem: "Library", category: "RecordingFileRemoval")
    private var protected = Set<String>()
    private var occupiedFolders = Set<String>()
    private var removed = Set<String>()
    private var failed = Set<String>()
    private var firstError: (any Error)?
    private var incompleteWalk = false

    init(database: SQLiteDatabase, location: LibraryLocation) {
        self.database = database
        self.location = location
    }

    func namedFiles() throws -> Set<String> {
        let chunks = try database.query("SELECT relativePath FROM chunk") { location.pathInLibrary(ofChunk: $0.text(0)) }
        let sounds = try database.query("SELECT relativePath FROM soundFile") { location.pathInLibrary(ofSound: $0.text(0)) }
        return Set(chunks).union(sounds)
    }

    func run(sweep: inout Bool, writing: Set<String>) -> [RecordingsDeletion.Problem] {
        let pending: Set<String>
        do {
            pending = Set(try database.query("SELECT path FROM fileToRemove") { $0.text(0) }).subtracting(writing)
            guard sweep || !pending.isEmpty else { return [] }
            // A loss of power must not bring back rows whose files have already gone.
            guard try database.checkpoint(.full) else { return [.checkpointBlocked(count: pending.count)] }
            protected = try namedFiles().union(writing)
        } catch {
            return [.journalNotUpdated(error: error)]
        }
        let root = open(location.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard root >= 0 else { return [.filesNotRemoved(count: pending.count, error: currentError)] }
        defer { close(root) }
        let roots = [location.chunksDirectory.lastPathComponent, location.soundsDirectory.lastPathComponent]
        // A directory entry can differ in case from its row on a case-insensitive volume.
        // Record the actual identities, including aliases of files being written.
        var identities = Set<FileID>()
        let pendingNames = Set(pending.map { ($0 as NSString).lastPathComponent.lowercased() })
        for path in protected {
            // Outside a sweep only aliases of a listed name can be unlinked.
            // Avoid opening every recording again for each rewritten movie.
            if !sweep, !pendingNames.contains((path as NSString).lastPathComponent.lowercased()) { continue }
            var folder = (path as NSString).deletingLastPathComponent
            while !folder.isEmpty, folder != "/", occupiedFolders.insert(folder).inserted {
                folder = (folder as NSString).deletingLastPathComponent
            }
            do {
                try withParent(of: path, in: root) { parent, name in
                    if let info = try information(name, in: parent) { identities.insert(FileID(info)) }
                }
            } catch {
                // If a reference cannot be resolved, no alias is safe to remove.
                return [.filesNotRemoved(count: pending.count, error: error)]
            }
        }
        for path in pending where !protected.contains(path) {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count > 1, roots.contains(String(parts[0])),
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
                record(POSIXError(.EINVAL), at: path)
                continue
            }
            do {
                try withParent(of: path, in: root) { parent, name in
                    try remove(name, at: path, in: parent, keeping: identities)
                }
            } catch {
                record(error, at: path)
            }
        }
        if sweep {
            for name in roots { visit(name, at: name, in: root, keeping: identities, prune: false) }
            sweep = incompleteWalk
        }
        var problems: [RecordingsDeletion.Problem] = []
        if let firstError { problems.append(.filesNotRemoved(count: failed.count, error: firstError)) }
        do {
            let forgotten = pending.intersection(removed)
            let newlyFailed = failed.subtracting(pending)
            if !forgotten.isEmpty || !newlyFailed.isEmpty {
                try database.transaction {
                    for path in forgotten { try database.run("DELETE FROM fileToRemove WHERE path = ?", path) }
                    for path in newlyFailed { try database.run("INSERT OR IGNORE INTO fileToRemove (path) VALUES (?)", path) }
                }
            }
        } catch {
            if !failed.isSubset(of: pending) { sweep = true }
            problems.append(.journalNotUpdated(error: error))
        }
        return problems
    }

    private struct FileID: Hashable {
        let device: dev_t
        let number: ino_t

        init(_ info: stat) {
            device = info.st_dev
            number = info.st_ino
        }
    }

    private var currentError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private func information(_ name: String, in parent: Int32) throws -> stat? {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        if errno == ENOENT { return nil }
        throw currentError
    }

    /// Each component is opened relative to a verified directory. A link swapped
    /// in after inspection cannot redirect unlinkat to a different folder.
    private func withParent(of path: String, in root: Int32, _ body: (Int32, String) throws -> Void) throws {
        let parts = path.split(separator: "/")
        guard let last = parts.last, !parts.contains("..") else { throw POSIXError(.EINVAL) }
        var parent = root
        defer { if parent != root { close(parent) } }
        for part in parts.dropLast() {
            let next = openat(parent, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if next < 0 {
                if errno == ENOENT {
                    if !protected.contains(path) { removed.insert(path) }
                    return
                }
                if errno == ELOOP || errno == ENOTDIR { return }
                throw currentError
            }
            if parent != root { close(parent) }
            parent = next
        }
        try body(parent, String(last))
    }

    private func remove(_ name: String, at path: String, in parent: Int32, keeping identities: Set<FileID>) throws {
        guard !protected.contains(path) else { return }
        if let info = try information(name, in: parent) {
            guard info.st_mode & mode_t(S_IFMT) != mode_t(S_IFLNK), !identities.contains(FileID(info)) else { return }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            if unlinkat(parent, name, 0) != 0 && errno != ENOENT { throw currentError }
        }
        removed.insert(path)
    }

    /// Prune empty day and month folders on the way back up. A writer may
    /// already have made its folder when a deferred sweep finally runs.
    private func visit(_ name: String, at path: String, in parent: Int32, keeping identities: Set<FileID>, prune: Bool) {
        let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else {
            if errno != ENOENT && errno != ELOOP && errno != ENOTDIR { walkFailed(currentError, at: path) }
            return
        }
        guard let stream = fdopendir(folder) else {
            walkFailed(currentError, at: path)
            close(folder)
            return
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { walkFailed(currentError, at: path) }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            guard let child = withUnsafeBytes(of: &entry.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }),
                  child != ".", child != ".." else { continue }
            let relative = path + "/" + child
            do {
                guard let info = try information(child, in: folder) else { continue }
                if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
                    visit(child, at: relative, in: folder, keeping: identities, prune: true)
                } else if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), !failed.contains(relative) {
                    do { try remove(child, at: relative, in: folder, keeping: identities) }
                    catch { record(error, at: relative) }
                }
            } catch {
                walkFailed(error, at: relative)
            }
        }
        if prune, !occupiedFolders.contains(path),
           unlinkat(parent, name, AT_REMOVEDIR) != 0, errno != ENOTEMPTY, errno != ENOENT {
            walkFailed(currentError, at: path)
        }
    }

    private func record(_ error: any Error, at path: String) {
        if firstError == nil { firstError = error }
        failed.insert(path)
        logger.error("Could not remove \(path): \(String(describing: error))")
    }

    private func walkFailed(_ error: any Error, at path: String) {
        incompleteWalk = true
        if firstError == nil { firstError = error }
        logger.error("Could not inspect or prune \(path): \(String(describing: error))")
    }
}
