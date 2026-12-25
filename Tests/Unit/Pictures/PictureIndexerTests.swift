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
        let loader = PictureEncoder.Loader(checkPlacement: { _ in Issue.record("A model was requested for an empty file") }, renewFiles: { _ in },
                                           loadFinder: { _ in throw CocoaError(.fileReadUnknown) }, loadEncoder: { _ in throw CocoaError(.fileReadUnknown) })
        let encoder = PictureEncoder(model: .standard, directory: TemporaryFolder.current, loader: loader)
        let pictures = PictureIndexer(library: library, encoder: encoder, clock: clock)
        #expect(await pictures.lookAtWaitingFrames())
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
        #expect(try await library.framesAwaitingPictures(limit: 3).isEmpty)
    }

    /// A chunk that cannot be opened for the moment keeps its frames waiting, and they are looked at once it opens again.
    /// One whose movie stays unreadable is given up after a few attempts.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aChunkThatCannotBeOpenedIsTriedAgain(opensLater: Bool) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")), retryInterval: .zero)
        let clock = TestClock()
        try await capture(in: library, clock: clock, pictures: nil)
        let model = PictureModel.standard
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: model.vectorRanges)
        let finds = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }, renewFiles: { _ in }, loadFinder: { _ in
            { _ in
                finds.withLock { $0 += 1 }
                return []
            }
        }) { _ in { inputs in inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) } } }
        let pictures = PictureIndexer(library: library, encoder: PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader), clock: clock)
        let frame = try #require(try await library.moment(at: start, reach: 1).frame)
        let path = library.location.chunkURL(relativePath: frame.reference.chunkRelativePath).path
        if opensLater {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        } else {
            try Data(repeating: 0xA5, count: 4_096).write(to: URL(filePath: path))
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        #expect(!(await pictures.lookAtWaitingFrames()))
        #expect(finds.withLock { $0 } == 2)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [frame.reference.id])
        if opensLater {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            #expect(await pictures.lookAtWaitingFrames())
            #expect(finds.withLock { $0 } == 3)
        } else {
            // Each attempt fails the same way; the third gives the frame up.
            #expect(!(await pictures.lookAtWaitingFrames()))
            #expect(await pictures.lookAtWaitingFrames())
            #expect(finds.withLock { $0 } == 2)
        }
        #expect(try await library.framesAwaitingPictures(limit: 10).isEmpty)
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
    }

    /// Each page is a chunk of its own.
    private func capture(_ pages: [String] = ["Page 0", "Page 1", "Page 2"], in library: Library, clock: TestClock, pictures: PictureIndexer?) async throws {
        let text = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: text, seeds: try await library.identifierSeeds()) { _ in nil }
        await pipeline.setPictureIndexer(pictures)
        for (index, page) in pages.enumerated() {
            let buffer = TestImages.pixelBuffer(lines: [page], width: 640, height: 360)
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
        }, renewFiles: { _ in }, loadFinder: { _ in throw Offline() }, loadEncoder: { _ in throw Offline() })
        let encoder = PictureEncoder(model: .standard, directory: TemporaryFolder.current, loader: loader)
        let pictures = PictureIndexer(library: library, encoder: encoder, clock: clock)
        try await capture(in: library, clock: clock, pictures: pictures)
        #expect(try await library.textProgress() == (read: 3, total: 3))
        #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
        #expect(await pictures.lookAtWaitingFrames() == unsupported)
        #expect(checks.withLock { $0 } == (unsupported ? 1 : 3))
        #expect(await pictures.raise(since: start) == unsupported)
        pictures.lower()
        #expect(checks.withLock { $0 } == (unsupported ? 1 : 4))
        #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
    }

    @Test(.timeLimit(.minutes(1))) func aKnownPictureDoesNotClearAnEncoderFailure() async throws {
        struct Offline: Error {}
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        try await capture(["Known picture", "Another picture", "Known picture"], in: library, clock: clock, pictures: nil)
        let model = PictureModel.standard
        let provenance = Provenance(identifier: "pictures", digest: "a", processingVersion: 1)
        try await library.preparePictures(for: provenance, ranges: model.vectorRanges)
        let predictions = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }, renewFiles: { _ in }, loadFinder: { _ in { _ in [] } }) { _ in
            { inputs in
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
        // The first pass ends with the known picture, after the other one failed. The next failure is
        // still the second in a row, so the pass after it waits and asks nothing of the model.
        for count in [2, 3, 3] {
            #expect(!(await pictures.lookAtWaitingFrames()))
            #expect(predictions.withLock { $0 } == count)
        }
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
        // The predictions of the image encoder as it was first loaded, which fails.
        let ofFirst = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in plans.withLock { $0 += 1 } }, renewFiles: { _ in }, loadFinder: { _ in { _ in [] } }) { _ in
            let first = loads.withLock { count in
                count += 1
                return count == 1
            }
            return { inputs in
                predictions.withLock { $0 += 1 }
                if first { ofFirst.withLock { $0 += 1 } }
                if ofModel && first { throw Offline() }
                return inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) }
            }
        }
        let encoder = PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader)
        let pictures = PictureIndexer(library: library, encoder: encoder, clock: clock)
        #expect(!(await pictures.lookAtWaitingFrames()))
        if ofModel {
            #expect(try await library.pictureProgress() == (lookedAt: 2, total: 3))
            // After it failed, the encoder is loaded again.
            #expect(ofFirst.withLock { $0 } == 1)
            #expect(loads.withLock { $0 } >= 2)
        } else {
            #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
            #expect(predictions.withLock { $0 } == 1)
            try await library.preparePictures(for: provenance, ranges: model.vectorRanges)
        }
        #expect(await pictures.raise(since: start))
        pictures.lower()
        #expect(plans.withLock { $0 } == 1)
        #expect(ofFirst.withLock { $0 } == 1)
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
    }

    /// The finder and the image encoder each take about 180 MB, so the one is released before the other is loaded.
    @Test(.timeLimit(.minutes(1))) func theFinderAndTheEncoderAreNeverLoadedTogether() async throws {
        /// The models loaded now.
        final class Loaded: Sendable {
            let count = Mutex(0)
            let loads = Mutex(0)

            /// One more model, released with what it returns.
            func hold() -> Held {
                loads.withLock { $0 += 1 }
                let before = count.withLock { count in
                    count += 1
                    return count - 1
                }
                #expect(before == 0, "A picture model was loaded while the other was")
                return Held(self)
            }
        }
        final class Held: Sendable {
            let loaded: Loaded
            init(_ loaded: Loaded) { self.loaded = loaded }
            deinit { loaded.count.withLock { $0 -= 1 } }
        }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        try await capture(in: library, clock: clock, pictures: nil)
        let model = PictureModel.standard
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: model.vectorRanges)
        let loaded = Loaded()
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }, renewFiles: { _ in }, loadFinder: { _ in
            let held = loaded.hold()
            return { _ in withExtendedLifetime(held) { [PixelBox(x: 1400, y: 700, width: 400, height: 300)] } }
        }) { _ in
            let held = loaded.hold()
            return { inputs in withExtendedLifetime(held) { inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) } } }
        }
        let pictures = PictureIndexer(library: library, encoder: PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader), clock: clock)
        #expect(await pictures.lookAtWaitingFrames())
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
        #expect(loaded.loads.withLock { $0 } >= 2)
    }

    /// No model is asked for while a chunk is open. Once it is sealed, all its frames are looked at without a request.
    @Test(.timeLimit(.minutes(1))) func aSealedChunkIsLookedAtInOnePass() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        let model = PictureModel.standard
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: model.vectorRanges)
        let loads = Mutex(0)
        // Counts the loads of both models.
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }, renewFiles: { _ in }, loadFinder: { _ in
            loads.withLock { $0 += 1 }
            return { _ in [] }
        }) { _ in
            loads.withLock { $0 += 1 }
            return { inputs in inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) } }
        }
        let pictures = PictureIndexer(library: library, encoder: PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader), clock: clock)
        let text = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: text, seeds: try await library.identifierSeeds(), clock: clock) { _, _ in Task { .observed(nil) } }
        await pipeline.setPictureIndexer(pictures)
        for index in 0..<3 {
            let buffer = TestImages.pixelBuffer(lines: ["Page \(index)"], width: 640, height: 360)
            pipeline.submit(CaptureSample(pixelBuffer: buffer, displayID: 1, date: start.addingTimeInterval(Double(index) * 2)))
        }
        // Waits for the samples, and seals nothing: no chunk is of another display.
        await pipeline.sealChunks(except: [1])
        await pictures.drain()
        #expect(loads.withLock { $0 } == 0)
        #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
        await pipeline.seal()
        while try await library.pictureProgress().lookedAt < 3 { await Task.yield() }
        // The finder, then the image encoder, each once.
        #expect(loads.withLock { $0 } == 2)
        await text.drain()
    }

    /// A frame that shows what the frame before it showed, but for a line a little longer away from its regions, gets that
    /// frame's pictures: the finder runs for the first and the third, and the image encoder for their cuts only.
    @Test(.timeLimit(.minutes(1))) func theFinderRunsOnlyWhereTheScreenChanged() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let clock = TestClock()
        let model = PictureModel.standard
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: model.vectorRanges)
        let finds = Mutex(0)
        let encoded = Mutex(0)
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }, renewFiles: { _ in }, loadFinder: { _ in
            { _ in
                finds.withLock { $0 += 1 }
                return [PixelBox(x: 1400, y: 700, width: 400, height: 300)]
            }
        }) { _ in
            { inputs in
                encoded.withLock { $0 += inputs.count }
                return inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) }
            }
        }
        let pictures = PictureIndexer(library: library, encoder: PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader), clock: clock)
        let text = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: text, seeds: try await library.identifierSeeds(), clock: clock) { _, _ in Task { .observed(nil) } }
        await pipeline.setPictureIndexer(pictures)
        for (index, first) in ["The same page", "The same page.", "Another page altogether, with more lines"].enumerated() {
            let page = first.hasSuffix(".") ? "The same page" : first
            let buffer = TestImages.pixelBuffer(lines: [first, page, page, page])
            pipeline.submit(CaptureSample(pixelBuffer: buffer, displayID: 1, date: start.addingTimeInterval(Double(index) * 2)))
        }
        await pipeline.seal()
        await pictures.drain()
        await text.drain()
        while try await library.pictureProgress().lookedAt < 3 { await Task.yield() }
        #expect(finds.withLock { $0 } == 2)
        // The second frame, with one line a little longer, shows the pictures of the first: it is not cut or encoded. The first and the
        // third are each encoded whole, and their region, blank on both, once.
        #expect(encoded.withLock { $0 } == 3)
    }
}
