import CoreVideo
import Foundation
import Testing
@testable import App

/// What was recorded in the last minutes is indexed soon while search is open.
@MainActor @Suite(.temporaryFolder) struct RecentIndexingTests {
    private actor UnreadyReader: TextReader {
        let provenance = "test"
        let persistent: Bool

        init(persistent: Bool) { self.persistent = persistent }

        private(set) var attempts = 0

        func prepare() throws {
            attempts += 1
            if persistent || attempts == 1 { throw TextRecognizer.NotReady() }
        }

        func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) async throws -> FrameText {
            try await TestReader().read(pixelBuffer, after: earlier, noise: noise, limit: limit, checkpoint: checkpoint)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func anOpenSearchRetriesAnUnreadyReaderOnlyOnce(persistent: Bool) async throws {
        let clock = TestClock()
        let reader = UnreadyReader(persistent: persistent)
        var system = SystemSources.test(clock: clock)
        system.textReader = reader
        let directory = TemporaryFolder.current.appending(path: "Library")
        let library = try Library(location: LibraryLocation(directory: directory))
        let date = Date.now.addingTimeInterval(-30)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date))
        try await library.insert(FrameRecord(id: 1, date: date, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "RecentIndexingTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: system
        )
        let recent = services.recentIndexing
        recent.begin()
        await clock.advance(by: .seconds(4))
        await recent.settled()
        #expect(await reader.attempts == 2)
        // Only a ready reader reaches the missing file. Otherwise the image waits.
        #expect(try await library.framesAwaitingText(limit: 1).count == (persistent ? 1 : 0))
        #expect(!recent.isLacking)
        recent.end()
    }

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
        let services = await AppServices(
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

    /// Search names the pictures of the last minutes alone only while nothing else waits:
    /// a frame whose text waits is indexing in general, whatever its pictures.
    @Test func progressSaysWhenOnlyPicturesWait() {
        let picturesOnly = RecentIndexing.Progress(waiting: (text: 0, pictures: 3), outOf: 12)
        #expect(picturesOnly == .init(fraction: 0.75, isPicturesOnly: true))
        #expect(!RecentIndexing.Progress(waiting: (text: 2, pictures: 6), outOf: 12).isPicturesOnly)
        #expect(!RecentIndexing.Progress(waiting: (text: 4, pictures: 0), outOf: 8).isPicturesOnly)
        #expect(RecentIndexing.Progress(waiting: (text: 4, pictures: 0), outOf: 8).fraction == 0.5)
    }
}
