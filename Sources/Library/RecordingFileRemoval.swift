import Darwin
import Foundation
import OSLog

/// The files of recordings on the disk, by their paths in the library's folder. Each folder of
/// a path is opened relative to the one before it and a link is never followed, so a link
/// swapped in cannot send a removal elsewhere.
nonisolated struct RecordingFileRemoval {
    let location: LibraryLocation
    private let logger = Logger(subsystem: "Library", category: "RecordingFileRemoval")

    init(location: LibraryLocation) {
        self.location = location
    }

    private var roots: [String] { [location.chunksDirectory.lastPathComponent, location.soundsDirectory.lastPathComponent] }

    /// Removes the regular files at `paths`. A path that is already gone counts as removed.
    /// - Returns: The paths that are gone.
    func remove(_ paths: [String]) -> [String] {
        let root = open(location.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard root >= 0 else {
            logger.error("Could not open the library's folder: \(String(describing: Self.currentError))")
            return []
        }
        defer { close(root) }
        return paths.filter { path in
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            do {
                guard parts.count > 1, roots.contains(String(parts[0])),
                      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { throw POSIXError(.EINVAL) }
                var parent = root
                defer { if parent != root { close(parent) } }
                for part in parts.dropLast() {
                    let next = openat(parent, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    if next < 0 {
                        // A folder that is gone holds nothing; a link in place of one is not followed.
                        if errno == ENOENT { return true }
                        throw Self.currentError
                    }
                    if parent != root { close(parent) }
                    parent = next
                }
                let name = String(parts[parts.count - 1])
                guard let info = try Self.information(name, in: parent) else { return true }
                guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
                if unlinkat(parent, name, 0) != 0 && errno != ENOENT { throw Self.currentError }
                return true
            } catch {
                logger.error("Could not remove \(path): \(String(describing: error))")
                return false
            }
        }
    }

    /// A movie or sound of the library's own name that no row names.
    struct UnnamedFile: Sendable, Equatable {
        /// Its path in the library's folder.
        let path: String
        /// The day its folders name, `nil` when they name none.
        let day: DateInterval?
        let created: Date
        let modified: Date
        /// The longest it can run, when that is known.
        var longest: TimeInterval?

        /// The latest time it can hold: the newer of its creation and its last change, which
        /// come after what was written in it. One that says it is older than its day says
        /// nothing true, and the end of the day stands for it.
        var latest: Date {
            let newer = max(created, modified)
            guard let day, newer < day.start else { return newer }
            return day.end
        }

        /// The latest time it can hold, for a deletion of a stretch of time: no later than the
        /// end of its day and `longest` after, the end of its day when that is not known, since
        /// a file copied back has the date of the copy, which would take it into every stretch
        /// since its day.
        var latestInStretch: Date {
            guard let day else { return latest }
            return min(latest, day.end.addingTimeInterval(longest ?? 0))
        }

        /// The earliest time it can hold: its creation when that falls in its day, else the
        /// start of its day; with no day, `latest`.
        var earliest: Date {
            guard let day else { return latest }
            return day.contains(created) ? created : day.start
        }
    }

    /// The movies and sounds of the library's own names (`LibraryLocation.isRecordingFile`)
    /// whose paths, in lower case, are not in `named`. A directory entry can differ in case from
    /// its row on a volume that ignores case. With `prune`, empty folders go on the way, which
    /// only the opening does, before anything writes in the folders.
    /// - Returns: The files, and whether every folder could be read: one that could not be can
    ///   hold more.
    func unnamedFiles(named: Set<String>, prune: Bool) -> (files: [UnnamedFile], isWhole: Bool) {
        let root = open(location.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard root >= 0 else {
            logger.error("Could not open the library's folder: \(String(describing: Self.currentError))")
            return ([], false)
        }
        defer { close(root) }
        var found: (files: [UnnamedFile], isWhole: Bool) = ([], true)
        for name in roots { visit(name, at: name, in: root, named: named, into: &found, prune: false, pruneBelow: prune) }
        return found
    }

    private func visit(
        _ name: String, at path: String, in parent: Int32, named: Set<String>, into found: inout (files: [UnnamedFile], isWhole: Bool), prune: Bool, pruneBelow: Bool
    ) {
        let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else {
            if errno != ENOENT && errno != ELOOP && errno != ENOTDIR {
                logger.error("Could not look in \(path): \(String(describing: Self.currentError))")
                found.isWhole = false
            }
            return
        }
        guard let stream = fdopendir(folder) else {
            logger.error("Could not look in \(path): \(String(describing: Self.currentError))")
            found.isWhole = false
            close(folder)
            return
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 {
                    logger.error("Could not look in \(path): \(String(describing: Self.currentError))")
                    found.isWhole = false
                }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            guard let child = withUnsafeBytes(of: &entry.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }),
                  child != ".", child != ".." else { continue }
            let relative = path + "/" + child
            do {
                guard let info = try Self.information(child, in: folder) else { continue }
                if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
                    visit(child, at: relative, in: folder, named: named, into: &found, prune: pruneBelow, pruneBelow: pruneBelow)
                } else if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), location.isRecordingFile(atPath: relative),
                          !named.contains(relative.lowercased()) {
                    found.files.append(UnnamedFile(
                        path: relative, day: location.dayOfRecordingFile(atPath: relative),
                        created: Self.date(info.st_birthtimespec), modified: Self.date(info.st_mtimespec)
                    ))
                }
            } catch {
                logger.error("Could not look at \(relative): \(String(describing: error))")
                found.isWhole = false
            }
        }
        if prune, unlinkat(parent, name, AT_REMOVEDIR) != 0, errno != ENOTEMPTY, errno != ENOENT {
            logger.error("Could not remove the empty folder \(path): \(String(describing: Self.currentError))")
        }
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
    }

    private static var currentError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func information(_ name: String, in parent: Int32) throws -> stat? {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        if errno == ENOENT { return nil }
        throw currentError
    }
}
