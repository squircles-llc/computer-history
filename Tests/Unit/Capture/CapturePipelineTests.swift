import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder) struct CapturePipelineTests {
    @Test(.timeLimit(.minutes(1))) func overdueChunksAreSealedOnceBehindPendingSamples() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library"))
        let library = try Library(location: location)
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: TestReader())
        let held = TestSuspension()
        defer { held.release() }
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock) { date in
            if date == start + 299 { await held.suspendOnce() }
            return nil
        }
        let origin = clock.now
        let image = TestImages.pixelBuffer(lines: ["Page"], width: 640, height: 360)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start))
        clock.advance(to: origin.advanced(by: .seconds(60)))
        // The Mac's date has moved back. The newer file is still a minute younger.
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 2, date: start - 600))
        await pipeline.sealChunks(except: [1, 2])
        clock.advance(to: origin.advanced(by: .seconds(299)))
        #expect(pipeline.sealOverdue() == nil)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start + 299))
        clock.advance(to: origin.advanced(by: .seconds(300)))
        let first = try #require(pipeline.sealOverdue())
        try await held.waitForArrival(during: first)
        #expect(pipeline.sealOverdue() == first)
        held.release()
        await first.value
        #expect(pipeline.unreadableFrom == start - 600)
        #expect(try await library.unsealedChunks().map(\.id) == [2])
        clock.advance(to: origin.advanced(by: .seconds(359)))
        #expect(pipeline.sealOverdue() == nil)
        clock.advance(to: origin.advanced(by: .seconds(360)))
        await pipeline.sealOverdue()?.value
        #expect(pipeline.unreadableFrom == .distantFuture)
        #expect(try await library.unsealedChunks().isEmpty)
        #expect(pipeline.sealOverdue() == nil)
        await indexer.drain()
        try await library.close()
    }

    /// A display that went away has its chunk finished when capture starts again without it;
    /// the chunk of a display still there stays open for its next frames.
    @Test(.timeLimit(.minutes(1))) func theChunkOfADisplayThatWentAwayIsFinished() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Pipeline-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Main"]), displayID: 1, date: Date()))
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Gone"]), displayID: 2, date: Date()))
        await pipeline.sealChunks(except: [1, 2])
        #expect(try await library.unsealedChunks().count == 2)
        await pipeline.sealChunks(except: [1])
        let open = try await library.unsealedChunks()
        #expect(open.count == 1)
        // Display 1's chunk was made first.
        #expect(open.first?.id == (try await library.identifierSeeds()).chunk - 1)
        await pipeline.seal()
        #expect(try await library.unsealedChunks().isEmpty)
        try await library.close()
    }
}
