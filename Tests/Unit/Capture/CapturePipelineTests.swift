import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder) struct CapturePipelineTests {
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
