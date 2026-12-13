import Foundation
import Testing
@testable import App

/// Each run keeps its test folders together. The next run removes them after the host
/// exits, when even a library retained by AppKit has closed all its SQLite files.
struct TemporaryFolder: SuiteTrait, TestTrait, TestScoping {
    @TaskLocal private static var folder: URL?

    /// The test case's own folder within the run.
    static var current: URL {
        guard let folder else { preconditionFailure("The suite has no .temporaryFolder trait") }
        return folder
    }

    var isRecursive: Bool { true }

    @concurrent func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        let folder = try Self.run.get().directory.appending(path: UUID().uuidString)
        try await Self.$folder.withValue(folder) { try await function() }
    }

    private static let run = Result {
        let identifier = Bundle(for: WindowsStayOffScreen.self).bundleIdentifier!
        return try Run(in: FileManager.default.temporaryDirectory.appending(path: identifier))
    }

    /// Prepare the run before the first test case starts its clock.
    static func prepare() { _ = run }

    struct Run: Sendable {
        let directory: URL
        private let lock: LibraryLock

        init(in parent: URL) throws {
            let files = FileManager.default
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            // Serialize creation and collection. A concurrent host must never see a
            // new folder between its creation and the acquisition of its lock.
            let gate = open(parent.path, O_RDONLY | O_CLOEXEC | O_EXLOCK)
            guard gate >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(gate) }
            let name = UUID().uuidString
            directory = parent.appending(path: name)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            lock = try LibraryLock(directory: directory)
            // An old folder that cannot be removed is for the next host to try.
            let previous = try? files.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            for old in previous ?? [] where old.lastPathComponent != name && UUID(uuidString: old.lastPathComponent) != nil {
                guard let info = try? old.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      info.isDirectory == true, info.isSymbolicLink == false, let held = try? LibraryLock(directory: old)
                else { continue }
                withExtendedLifetime(held) { try? files.removeItem(at: old) }
            }
        }
    }
}

extension Trait where Self == TemporaryFolder {
    /// Gives each test case of the suite a folder of its own for the life of the host.
    static var temporaryFolder: Self { Self() }
}
