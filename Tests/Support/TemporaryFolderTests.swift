import Foundation
import Testing

@Suite(.temporaryFolder) struct TemporaryFolderTests {
    @Test func concurrentRunsKeepEachOthersFilesUntilTheyEnd() throws {
        let parent = TemporaryFolder.current
        let first = try TemporaryFolder.Run(in: parent)
        var run: TemporaryFolder.Run? = try TemporaryFolder.Run(in: parent)
        let other = try #require(run).directory.appending(path: "example")
        try Data().write(to: other)
        run = nil
        #expect(FileManager.default.fileExists(atPath: other.path))
        let next = try TemporaryFolder.Run(in: parent)
        withExtendedLifetime((first, next)) {
            #expect(FileManager.default.fileExists(atPath: first.directory.path))
            #expect(FileManager.default.fileExists(atPath: next.directory.path))
            #expect(!FileManager.default.fileExists(atPath: other.path))
        }
    }

    @Test func concurrentStartsKeepLiveFoldersAndIgnoreUnrelatedFiles() async throws {
        let parent = TemporaryFolder.current
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let unrelated = parent.appending(path: UUID().uuidString)
        try Data().write(to: unrelated)
        let runs = try await withThrowingTaskGroup(of: TemporaryFolder.Run.self) { group in
            for _ in 0..<6 { group.addTask { try TemporaryFolder.Run(in: parent) } }
            var runs: [TemporaryFolder.Run] = []
            for try await run in group { runs.append(run) }
            return runs
        }
        withExtendedLifetime(runs) {
            #expect(runs.count == 6)
            #expect(runs.allSatisfy { FileManager.default.fileExists(atPath: $0.directory.path) })
            #expect(FileManager.default.fileExists(atPath: unrelated.path))
        }
    }
}
