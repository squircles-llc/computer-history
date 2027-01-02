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

    /// A library of three chunks whose frames wait for their pictures, and an indexer whose finder counts the frames it looks at.
    private func waitingChunks() async throws -> (library: Library, pictures: PictureIndexer, clock: TestClock, finds: Finds) {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")), retryInterval: .zero)
        let clock = TestClock()
        try await capture(in: library, clock: clock, pictures: nil)
        let model = PictureModel.standard
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: model.vectorRanges)
        let finds = Finds()
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }, renewFiles: { _ in }, loadFinder: { _ in
            { _ in
                finds.count.withLock { $0 += 1 }
                return []
            }
        }) { _ in { inputs in inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) } } }
        let pictures = PictureIndexer(library: library, encoder: PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader), clock: clock)
        return (library, pictures, clock, finds)
    }

    /// How many frames the finder looked at.
    private final class Finds: Sendable {
        let count = Mutex(0)
    }

    private func chunkPath(at date: Date, in library: Library) async throws -> (frame: Int64, path: String) {
        let frame = try #require(try await library.moment(at: date, reach: 1).frame)
        return (frame.reference.id, library.location.chunkURL(relativePath: frame.reference.chunkRelativePath).path)
    }

    /// A new finder looks at every frame again in the background, and what was just recorded asks for none of them.
    @Test(.timeLimit(.minutes(1))) func aNewFinderLooksAtTheFramesAgain() async throws {
        let (library, pictures, _, finds) = try await waitingChunks()
        #expect(await pictures.lookAtWaitingFrames())
        #expect(finds.count.withLock { $0 } == 3)
        let encoder = Provenance(identifier: "pictures", digest: "a", processingVersion: 1), finder = Provenance(identifier: "finder", digest: "b", processingVersion: 1)
        try await library.preparePictures(for: PictureProvenance(vectors: encoder, regions: finder), ranges: PictureModel.standard.vectorRanges)
        #expect(try await library.framesAwaitingPictures(limit: 10).count == 1)
        #expect(try await library.pictureProgress() == (lookedAt: 0, total: 3))
        #expect(await pictures.raise(since: start))
        #expect(finds.count.withLock { $0 } == 3)
        #expect(await pictures.lookAtWaitingFrames())
        #expect(finds.count.withLock { $0 } == 6)
        #expect(try await library.framesAwaitingPictures(limit: 10).isEmpty)
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
    }

    /// A chunk that cannot be opened for the moment keeps its frames waiting, and they are looked at once it opens again.
    @Test(.timeLimit(.minutes(1))) func aChunkThatCannotBeOpenedForTheMomentIsLookedAtLater() async throws {
        let (library, pictures, _, finds) = try await waitingChunks()
        let (frame, path) = try await chunkPath(at: start, in: library)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        #expect(!(await pictures.lookAtWaitingFrames()))
        #expect(finds.count.withLock { $0 } == 2)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [frame])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(await pictures.lookAtWaitingFrames())
        #expect(finds.count.withLock { $0 } == 3)
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
    }

    /// While no chunk can be decoded, as when the decoder is away for a while, a failure says nothing about the chunk:
    /// however long it lasts and however often the chunks are tried, no frame is given up.
    @Test(.timeLimit(.minutes(1))) func noFrameIsGivenUpWhileNoChunkCanBeDecoded() async throws {
        let (library, pictures, _, finds) = try await waitingChunks()
        var paths: [String] = []
        for index in 0..<3 { paths.append(try await chunkPath(at: start.addingTimeInterval(Double(index) * 2), in: library).path) }
        for path in paths { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path) }
        defer { for path in paths { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) } }
        for _ in 0..<6 {
            #expect(!(await pictures.lookAtWaitingFrames()))
            #expect(try await library.framesAwaitingPictures(limit: 10).count == 1)
        }
        #expect(try await library.framesAwaiting(since: start).pictures == 3)
        for path in paths { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        #expect(await pictures.lookAtWaitingFrames())
        #expect(finds.count.withLock { $0 } == 3)
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
    }

    /// A damaged chunk among chunks that are decoded is given up after three attempts.
    @Test(.timeLimit(.minutes(1))) func aDamagedChunkAmongGoodOnesIsGivenUp() async throws {
        let (library, pictures, clock, finds) = try await waitingChunks()
        let (frame, path) = try await chunkPath(at: start, in: library)
        try Data(repeating: 0xA5, count: 4_096).write(to: URL(filePath: path))
        #expect(!(await pictures.lookAtWaitingFrames()))
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [frame])
        // A new chunk is decoded before each attempt, newest first.
        try await capture(["Page 3"], from: 3, in: library, clock: clock, pictures: nil)
        #expect(!(await pictures.lookAtWaitingFrames()))
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [frame])
        try await capture(["Page 4"], from: 4, in: library, clock: clock, pictures: nil)
        #expect(await pictures.lookAtWaitingFrames())
        #expect(finds.count.withLock { $0 } == 4)
        #expect(try await library.framesAwaitingPictures(limit: 10).isEmpty)
        #expect(try await library.pictureProgress() == (lookedAt: 5, total: 5))
    }

    /// Each page is a chunk of its own.
    private func capture(_ pages: [String] = ["Page 0", "Page 1", "Page 2"], from first: Int = 0, in library: Library, clock: TestClock, pictures: PictureIndexer?) async throws {
        let text = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: text, seeds: try await library.identifierSeeds()) { _ in nil }
        await pipeline.setPictureIndexer(pictures)
        for (index, page) in pages.enumerated() {
            let buffer = TestImages.pixelBuffer(lines: [page], width: 640, height: 360)
            pipeline.submit(CaptureSample(pixelBuffer: buffer, displayID: 1, date: start.addingTimeInterval(Double(first + index) * 2)))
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

    /// Three gray screens, each of its own level, sealed in one chunk whose frames wait for their pictures. The finder is told which it looks at.
    private func threeScreens(
        idleInterval: Duration = .seconds(5), finderWasLoaded: @escaping @Sendable () -> Void = {}, _ find: @escaping @Sendable (_ screen: Int) async throws -> [PixelBox]
    ) async throws -> (library: Library, pictures: PictureIndexer) {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")), commitInterval: .zero)
        let clock = TestClock()
        let model = PictureModel.standard
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: model.vectorRanges)
        let text = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: text, seeds: try await library.identifierSeeds(), clock: clock) { _, _ in Task { .observed(nil) } }
        for index in 0..<3 {
            let buffer = TestImages.pixelBuffer(width: 1920, height: 1080) { context in
                context.setFillColor(gray: 0.2 + 0.3 * CGFloat(index), alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 1920, height: 1080))
            }
            pipeline.submit(CaptureSample(pixelBuffer: buffer, displayID: 1, date: start.addingTimeInterval(Double(index) * 2)))
        }
        await pipeline.seal()
        await text.drain()
        let loader = PictureEncoder.Loader(checkPlacement: { _ in }, renewFiles: { _ in }, loadFinder: { _ in
            finderWasLoaded()
            return { input in try await find(min(2, max(0, Int((Double(input.picture.bytes[1]) / 255 - 0.05) / 0.3)))) }
        }) { _ in
            { inputs in inputs.map { _ in [Float](repeating: 0.01, count: model.dimension) } }
        }
        let encoder = PictureEncoder(model: model, directory: TemporaryFolder.current, loader: loader, idleInterval: idleInterval)
        return (library, PictureIndexer(library: library, encoder: encoder, clock: clock))
    }

    /// Two frames are with the finder at once and a third waits, and each frame gets the pictures found on it.
    @Test(.timeLimit(.minutes(1))) func theFinderLooksAtTwoFramesTogether() async throws {
        struct State {
            var inWork = 0, most = 0
        }
        let state = Mutex(State())
        let (library, pictures) = try await threeScreens { screen in
            state.withLock { state in
                state.inWork += 1
                state.most = max(state.most, state.inWork)
            }
            // The first two are done only once both are in work, and a third has had time to come.
            if screen < 2 {
                while state.withLock({ $0.most }) < 2 { await Task.yield() }
                try await Task.sleep(for: .milliseconds(200))
            }
            state.withLock { $0.inWork -= 1 }
            return [PixelBox(x: 480 * Double(screen), y: 108, width: 480, height: 216)]
        }
        #expect(await pictures.lookAtWaitingFrames())
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
        #expect(state.withLock { $0.most } == 2)
        try await library.commit()
        let shown = try SQLiteDatabase.beside(library).query(
            "SELECT frame.chunkIndex, framePicture.box FROM framePicture JOIN frame ON frame.id = framePicture.frameID ORDER BY frame.chunkIndex"
        ) { ($0.integer(0), FramePicture.unpacked($0.data(1))) }.filter { $0.1.width < 1 }
        #expect(shown.map(\.0) == [0, 1, 2])
        #expect(shown.map { Int(($0.1.minX * 4).rounded()) } == [0, 1, 2])
    }

    /// The finder fails on the first frame while the second is with it: the third is not given to it any more. The first
    /// waits for the next request, and the others are done in this one.
    @Test(.timeLimit(.minutes(1))) func aFailureEndsTheReadingOfTheChunk() async throws {
        let screens = Mutex([Int]())
        let (library, pictures) = try await threeScreens { screen in
            let isFirstLook = screens.withLock { screens in
                screens.append(screen)
                return screens.count <= 2
            }
            if isFirstLook {
                while screens.withLock({ $0.count }) < 2 { await Task.yield() }
                if screen == 0 { throw CocoaError(.featureUnsupported) }
                // Had the second ended first, the third would have taken its place before the failure was known.
                try await Task.sleep(for: .seconds(2))
            }
            return []
        }
        #expect(await !pictures.lookAtWaitingFrames())
        #expect(screens.withLock { $0.sorted() } == [0, 1, 1, 2])
        #expect(try await library.pictureProgress() == (lookedAt: 2, total: 3))
        #expect(await pictures.lookAtWaitingFrames())
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
    }

    /// A finder that takes longer than a model stays loaded without use is not released, and loaded again, under its frames.
    @Test(.timeLimit(.minutes(1))) func aModelInUseIsNotReleased() async throws {
        let loads = Loads(), begun = Mutex(0)
        let (library, pictures) = try await threeScreens(idleInterval: .milliseconds(20), finderWasLoaded: { loads.count.withLock { $0 += 1 } }) { screen in
            // Each of the first two is done only once the next is in work, so the finder is in use without a break.
            begun.withLock { $0 += 1 }
            while begun.withLock({ $0 }) < min(screen + 2, 3) { try await Task.sleep(for: .milliseconds(5)) }
            try await Task.sleep(for: .milliseconds(200))
            return []
        }
        #expect(await pictures.lookAtWaitingFrames())
        #expect(try await library.pictureProgress() == (lookedAt: 3, total: 3))
        #expect(loads.count.withLock { $0 } == 1)
    }

    /// How many times the finder was loaded.
    private final class Loads: Sendable {
        let count = Mutex(0)
    }

    /// The encoder for queries is held while search is open and loaded without being waited
    /// for, and a let-go or a replacement that comes meanwhile wins: each hold is let go once.
    @Test func theEncoderForQueriesIsHeldOnlyWhileSearchIsOpen() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        // No files: each load fails at once, and the holds count all the same.
        func encoder() -> PictureQueryEncoder {
            PictureQueryEncoder(model: .standard, directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        }
        func held(_ encoders: PictureQueryEncoder...) async -> [Bool] {
            var held: [Bool] = []
            for encoder in encoders { held.append(await encoder.isHeld) }
            return held
        }
        /// Whether the holds come to `expected` within a few seconds: they move in their own time.
        func settle(_ expected: [Bool], _ encoders: PictureQueryEncoder...) async throws -> Bool {
            for _ in 0..<300 {
                var held: [Bool] = []
                for encoder in encoders { held.append(await encoder.isHeld) }
                if held == expected { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        let first = encoder(), second = encoder(), third = encoder()
        let search = PictureSearch(library: library, encoder: first)
        #expect(await held(first) == [false])
        await search.holdModel()
        #expect(await held(first) == [true])
        // Replaced while held: the new one is held, the old one let go.
        await search.setEncoder(second)
        #expect(try await settle([false, true], first, second))
        // Replaced and closed at once: nothing stays held.
        await search.setEncoder(third)
        await search.letGoOfModel()
        #expect(try await settle([false, false, false], first, second, third))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await held(first, second, third) == [false, false, false])
        // Opened again: the current one is held.
        await search.holdModel()
        #expect(await held(second, third) == [false, true])
        await search.letGoOfModel()
        #expect(await held(third) == [false])
    }
}
