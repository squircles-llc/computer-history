import Darwin
import Foundation
import Testing

/// A folder of its own for each test of a suite, removed once the test has returned and
/// nothing has a file in it open.
///
/// A folder removed while a library in it still has its database open makes SQLite report
/// the database's files as unlinked while in use. What a test made may outlive the test for
/// a moment (work it started that is still finishing), so the folder is removed only once
/// this process has none of its files open. A folder whose files stay open, because AppKit
/// keeps views that hold a library, is left for the system to clear with the other
/// temporary files.
struct TemporaryFolder: SuiteTrait, TestTrait, TestScoping {
    @TaskLocal private static var folder: URL?

    /// How long what a test made may keep files of its folder open after the test returned.
    private static let closingTime: Duration = .seconds(2)

    /// The folder of the test that is running. Things a test makes go in folders of their own
    /// inside it.
    static var current: URL {
        guard let folder else { preconditionFailure("The suite has no .temporaryFolder trait") }
        return folder
    }

    var isRecursive: Bool { true }

    @concurrent func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        // A suite's own scope comes before its tests; each test case gets a folder of its own.
        guard testCase != nil else { return try await function() }
        let folder = FileManager.default.temporaryDirectory.appending(path: "Tests-\(UUID().uuidString)")
        do {
            try await Self.$folder.withValue(folder) { try await function() }
        } catch {
            await Self.remove(folder)
            throw error
        }
        await Self.remove(folder)
    }

    private static func remove(_ folder: URL) async {
        let deadline = ContinuousClock.now + closingTime
        while hasOpenFiles(in: folder) {
            guard ContinuousClock.now < deadline else { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Whether this process has a file inside the folder open.
    private static func hasOpenFiles(in folder: URL) -> Bool {
        // The paths of open files are given with links resolved, as `realpath` resolves them.
        guard let resolved = realpath(folder.path(percentEncoded: false), nil) else { return false }
        defer { free(resolved) }
        let prefix = String(decoding: UnsafeRawBufferPointer(start: resolved, count: strlen(resolved)), as: UTF8.self) + "/"
        let pid = getpid()
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        guard filled > 0 else { return false }
        return descriptors.prefix(Int(filled) / stride).contains { descriptor in
            guard descriptor.proc_fdtype == PROX_FDTYPE_VNODE else { return false }
            var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor.proc_fd, F_GETPATH, &path) != -1 else { return false }
            return String(decoding: path.prefix { $0 != 0 }, as: UTF8.self).hasPrefix(prefix)
        }
    }
}

extension Trait where Self == TemporaryFolder {
    /// Gives each test of the suite a folder that is removed once the test has returned and
    /// nothing has a file in it open.
    static var temporaryFolder: Self { Self() }
}
