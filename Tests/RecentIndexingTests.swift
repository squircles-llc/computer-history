import Foundation
import Testing
@testable import App

/// What was recorded in the last minutes is indexed soon while search is open.
@MainActor @Suite(.temporaryFolder) struct RecentIndexingTests {
    @Test(.timeLimit(.minutes(1))) func theFramesOfTheLastMinutesAreDoneWhileSearchIsOpen() async throws {
        let directory = TemporaryFolder.current.appending(path: "RecentIndexingTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        // A frame older than the raise reaches, and one within it; both wait.
        let dates = [Date.now.addingTimeInterval(-2 * RecentIndexing.reach), Date.now.addingTimeInterval(-RecentIndexing.reach / 2)]
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: dates[0]))
        for (index, date) in dates.enumerated() {
            try await library.insert(FrameRecord(id: Int64(index + 1), date: date, chunkID: 1, chunkIndex: index, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        let services = AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "RecentIndexingTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let recent = services.recentIndexing
        #expect(!recent.isLacking)
        #expect(await recent.progress() == nil)

        recent.begin()
        // Search is open already: nothing begins a second time.
        recent.begin()
        await recent.settled()
        // The chunk has no file here, so the frame that was tried is found unreadable and waits no more.
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1])
        #expect(!recent.isLacking)
        #expect(await recent.progress() == nil)
        recent.end()

        // Opened again with nothing recent waiting, nothing is lacking at any time.
        recent.begin()
        await recent.settled()
        #expect(!recent.isLacking)
        recent.end()
    }
}
