import Foundation
import Synchronization
import Testing
@testable import App

@Suite(.temporaryFolder) struct PictureIndexerTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test(.timeLimit(.minutes(1))) func emptyMoviesNeedNoPictureModelOrRetry() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        try await capture(in: library, clock: clock, pictures: nil)
        for index in 0..<3 {
            let time = start.addingTimeInterval(Double(index) * 2)
            let frame = try #require(try await library.moment(at: time, reach: 1).frame)
            try Data().write(to: library.location.chunkURL(relativePath: frame.reference.chunkRelativePath))
        }
        let loader = PictureEncoder.Loader(checkPlacement: { _ in Issue.record("A model was requested for an empty file") }) { _ in
            throw CocoaError(.fileReadUnknown)
        }
        let encoder = PictureEncoder(model: .standard, directory: TemporaryFolder.current, loader: loader)
        let pictures = PictureIndexer(library: library, encoder: encoder, clock: clock)
        #expect(await pictures.lookAtWaitingFrames())
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
        #expect(try await library.framesAwaitingPictures(limit: 3).isEmpty)
    }

    private func capture(in library: Library, clock: TestClock, pictures: PictureIndexer?) async throws {
        let text = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: text, seeds: try await library.identifierSeeds()) { _ in nil }
        await pipeline.setPictureIndexer(pictures)
        for index in 0..<3 {
            let buffer = TestImages.pixelBuffer(lines: ["Page \(index)"], width: 640, height: 360)
            pipeline.submit(CaptureSample(pixelBuffer: buffer, displayID: 1, date: start.addingTimeInterval(Double(index) * 2)))
            await pipeline.seal()
            await pictures?.drain()
            await text.drain()
        }
    }

    /// A failed picture plan holds back only picture indexing. All frames still have both
    /// a readable recording and their text, and a search can try the picture model again.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func pictureFailureLeavesTextAndCaptureRunning(unsupported: Bool) async throws {
        struct Offline: Error {}
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        let checks = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in
            checks.withLock { $0 += 1 }
            if unsupported { throw PictureEncoder.PlacementError(operations: ["operation"]) }
            throw Offline()
        }, load: { _ in throw Offline() })
        let encoder = PictureEncoder(model: .standard, directory: TemporaryFolder.current, loader: loader)
        let pictures = PictureIndexer(library: library, encoder: encoder, clock: clock)
        try await capture(in: library, clock: clock, pictures: pictures)
        #expect(try await library.textProgress() == (read: 3, total: 3))
        #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
        #expect(await pictures.lookAtWaitingFrames() == unsupported)
        #expect(checks.withLock { $0 } == (unsupported ? 1 : 2))
        #expect(await pictures.raise(since: start) == unsupported)
        pictures.lower()
        #expect(checks.withLock { $0 } == (unsupported ? 1 : 3))
        #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
    }

    @Test(.timeLimit(.minutes(1))) func aKnownPictureDoesNotClearAnEncoderFailure() async throws {
        struct Offline: Error {}
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        try await capture(in: library, clock: clock, pictures: nil)
        let model = PictureModel.standard
        let provenance = Provenance(identifier: "pictures", digest: "a", processingVersion: 1)
        try await library.preparePictures(for: provenance, ranges: model.vectorRanges)
        let predictions = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }) { _ in
            PictureEncoder.ScreenModels(find: { _ in [] }) { inputs in
                let first = predictions.withLock { count in
                    count += 1
                    return count == 1
                }
                guard first else { throw Offline() }
                return inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) }
            }
        }
        let encoder = PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader)
        let pictures = PictureIndexer(library: library, encoder: encoder, clock: clock)
        let known = TestImages.pixelBuffer(lines: ["Known picture"], width: 640, height: 360)
        let other = TestImages.pixelBuffer(lines: ["Another picture"], width: 640, height: 360)
        for id in [Int64(1), 2, 3, 2] {
            pictures.enqueue(frameID: id, pixelBuffer: id == 2 ? other : known)
            await pictures.drain()
        }
        #expect(!(await pictures.lookAtWaitingFrames()))
        #expect(predictions.withLock { $0 } == 3)
        #expect(try await library.pictureProgress() == (lookedAt: 2, total: 3))
    }

    /// Three stored frames, all awaiting pictures. A bad first prediction leaves just
    /// that image waiting. A storage error ends the run before the next prediction.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func storedFramesRecoverAfterFailure(ofModel: Bool) async throws {
        struct Offline: Error {}
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        try await capture(in: library, clock: clock, pictures: nil)
        let model = PictureModel.standard
        let provenance = Provenance(identifier: "pictures", digest: "a", processingVersion: 1)
        if ofModel { try await library.preparePictures(for: provenance, ranges: model.vectorRanges) }
        let plans = Mutex(0)
        let loads = Mutex(0)
        let predictions = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in plans.withLock { $0 += 1 } }) { _ in
            let first = loads.withLock { count in
                count += 1
                return count == 1
            }
            return PictureEncoder.ScreenModels(find: { _ in [] }) { inputs in
                predictions.withLock { $0 += 1 }
                if ofModel && first { throw Offline() }
                return inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) }
            }
        }
        let encoder = PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader)
        let pictures = PictureIndexer(library: library, encoder: encoder, clock: clock)
        #expect(!(await pictures.lookAtWaitingFrames()))
        if ofModel {
            #expect(try await library.pictureProgress() == (lookedAt: 2, total: 3))
            #expect(loads.withLock { $0 } == 2)
        } else {
            #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
            #expect(predictions.withLock { $0 } == 1)
            try await library.preparePictures(for: provenance, ranges: model.vectorRanges)
        }
        #expect(await pictures.raise(since: start))
        pictures.lower()
        #expect(plans.withLock { $0 } == 1)
        #expect(loads.withLock { $0 } == (ofModel ? 2 : 1))
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
    }
}
