import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import App

/// Model faults never make a decodable image unreadable.
@Suite(.temporaryFolder) struct TextIndexerTests {
    private struct Offline: Error {}

    private actor Reader: TextReader {
        let provenance: String
        private var preparationFailures: Int
        private var failures: [any Error]
        private(set) var preparations = 0
        private(set) var readings = 0

        init(provenance: String = "test", preparationFailures: Int = 0, failures: [any Error]) {
            self.provenance = provenance
            self.preparationFailures = preparationFailures
            self.failures = failures
        }

        func prepare() throws {
            preparations += 1
            if preparationFailures > 0 {
                preparationFailures -= 1
                throw Offline()
            }
        }

        func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) throws -> FrameText {
            readings += 1
            if !failures.isEmpty { throw failures.removeFirst() }
            let line = FrameContent.Line(text: "Recovered", box: CGRect(x: 0, y: 0, width: 1, height: 1))
            return FrameText(content: FrameContent(lines: [line]), record: nil)
        }
    }

    private actor PreparingReader: TextReader {
        let provenance = "preparing"
        let start: AsyncStream<Void>.Continuation
        let compilation: Task<Void, Never>
        /// Whether a frame is expected to be read once the reader is ready.
        let reads: Bool
        private(set) var preparations = 0

        init(start: AsyncStream<Void>.Continuation, compilation: Task<Void, Never>, reads: Bool = false) {
            self.reads = reads
            self.start = start
            self.compilation = compilation
        }

        func prepare() async {
            preparations += 1
            start.yield()
            await compilation.value
        }

        func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) throws -> FrameText {
            if reads { return FrameText(content: FrameContent(lines: [.init(text: "Page", box: CGRect(x: 0, y: 0, width: 1, height: 1))]), record: nil) }
            Issue.record("The frame should still be waiting for preparation")
            throw Offline()
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aLongPreparationCanBeLeftWithoutStartingAnother(cancel: Bool) async throws {
        let (starts, started) = AsyncStream.makeStream(of: Void.self)
        let (releases, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        let reader = PreparingReader(start: started, compilation: Task { for await _ in releases { break } })
        let clock = TestClock()
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let indexer = TextIndexer(library: library, clock: clock, reader: reader)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        let image = TestImages.pixelBuffer(lines: ["Page"], width: 640, height: 360)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start))
        await pipeline.seal()
        for await _ in starts { break }
        if cancel {
            indexer.giveUpWaitingFrames()
        } else {
            await clock.advance(by: .seconds(120))
        }
        await indexer.drain()
        #expect(!(await indexer.readWaitingFrames()))
        #expect(await reader.preparations == 1)
        #expect(try await library.moment(at: start, reach: 1).frame?.textState == .notRead)
    }

    /// The first request runs past its deadline and, like Vision, ignores cancellation.
    private actor CompilingReader: TextReader {
        let provenance = "compiling"
        let inParallel: Bool
        let start: AsyncStream<Void>.Continuation
        let compilation: Task<Void, Never>
        private(set) var calls = 0
        private(set) var firstRequest: TimeLimit.Bound?

        init(start: AsyncStream<Void>.Continuation, inParallel: Bool, compilation: Task<Void, Never>) {
            self.inParallel = inParallel
            self.start = start
            self.compilation = compilation
        }

        func prepare() async throws {}

        func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) async throws -> FrameText {
            calls += 1
            if calls == 1 {
                firstRequest = limit
                try await limit.run(inParallel: inParallel) { [start, compilation] in
                    start.yield()
                    await compilation.value
                }
            }
            return FrameText(content: FrameContent(lines: []), record: nil)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aTimeoutReservesOnlyTheReaderUsedByTheRequest(inParallel: Bool) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let (starts, started) = AsyncStream.makeStream(of: Void.self)
        let (releases, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        let reader = CompilingReader(start: started, inParallel: inParallel, compilation: Task { for await _ in releases { break } })
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: reader)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        let image = TestImages.pixelBuffer(lines: ["Page"], width: 640, height: 360)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start))
        await pipeline.seal()
        for await _ in starts { break }
        await clock.advance(by: TextIndexer.backgroundTimeLimit)
        await indexer.drain()
        #expect(try await library.moment(at: start, reach: 1).frame?.textState == .unfinished)

        let second = start.addingTimeInterval(2)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: second))
        await pipeline.seal()
        // Awaiting a drain directly would raise the new frame to the test's priority.
        let (drains, drained) = AsyncStream.makeStream(of: Void.self)
        Task(priority: .background) { await indexer.drain(); drained.yield() }
        for await _ in drains { break }
        // A frame raised mid-read can have timed out on a parallel tile even though it
        // started on the serial reader. The other reader is available in either case.
        #expect(await reader.calls == (inParallel ? 2 : 1))
        #expect(try await library.moment(at: second, reach: 1).frame?.textState == (inParallel ? .read : .notRead))
        #expect(await indexer.raise(since: start) == !inParallel)
        indexer.lower()
        #expect(await reader.calls == (inParallel ? 2 : 3))

        let first = try #require(await reader.firstRequest)
        #expect(first.hasWorkInFlight(inParallel: inParallel))
        #expect(!first.hasWorkInFlight(inParallel: !inParallel))
        release.finish()
        while first.hasWorkInFlight(inParallel: inParallel) {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(await indexer.raise(since: start))
        indexer.lower()
        #expect(try await library.textProgress() == (read: 2, total: 2))
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start.addingTimeInterval(4)))
        await pipeline.seal()
        Task(priority: .background) { await indexer.drain(); drained.yield() }
        for await _ in drains { break }
        #expect(await reader.calls == 4)
        #expect(try await library.textProgress() == (read: 3, total: 3))
    }

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func capture(
        _ count: Int, reader: Reader, clock: TestClock = TestClock(), retryInterval: Duration = Library.standardRetryInterval
    ) async throws -> (Library, TextIndexer) {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")), retryInterval: retryInterval)
        let indexer = TextIndexer(library: library, clock: clock, reader: reader)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        for index in 0..<count {
            let date = start.addingTimeInterval(Double(index) * 2)
            pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Page \(index)"], width: 640, height: 360), displayID: 1, date: date))
            await pipeline.seal()
            await indexer.drain()
        }
        return (library, indexer)
    }

    @Test(.timeLimit(.minutes(1))) func nextReaderBatchRestoresSearchAfterATransientCleanupFailure() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library"))
        let library = try Library(location: location, commitInterval: nil)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: Reader(failures: []))
        try await library.prepareText(for: "test")
        let kept = Library.orderLength + 1
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: kept, byteCount: 0)
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Journal", url: nil, displayID: 1, startDate: start, endDate: nil
        ))
        // Shorter passages rank ahead of the final one. If detached entries
        // still take places, they can fill the entire order without a result.
        for index in 1...kept {
            let id = Int64(index)
            try await library.insert(FrameRecord(
                id: id, date: start.addingTimeInterval(Double(index)), chunkID: 1, chunkIndex: index - 1, windowSpanID: 1
            ))
            let text = index == kept ? "A single lapwing standing by the water at the far end of the field" : "lapwing \(index)"
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: id)
        }
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("CREATE TRIGGER refuse BEFORE DELETE ON passage BEGIN SELECT RAISE(ABORT, 'refused'); END")
        for id in 1..<kept { try await library.setNoText(forFrame: Int64(id)) }
        try await library.commit()
        #expect(await indexer.readWaitingFrames())
        #expect(try database.query("SELECT COUNT(*) FROM entry WHERE passageID IS NOT NULL") { $0.integer(0) } == [Int64(kept)])
        try database.execute("DROP TRIGGER refuse")
        #expect(await indexer.readWaitingFrames())
        #expect(try database.query("SELECT COUNT(*) FROM entry WHERE passageID IS NOT NULL") { $0.integer(0) } == [1])
        #expect(try await library.search(SearchQuery(text: "lapwing")).compactMap(\.frame?.id) == [Int64(kept)])
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func lastFrameOnAnUnchangedDisplayCanBeReadAfterFiveMinutes() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let reader = Reader(failures: [Offline()])
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: reader)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock) { _ in nil }
        let images = Mutex(0)
        let recorder = ScreenRecorder(
            clock: clock,
            displays: { _ in
                [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) {
                    images.withLock { $0 += 1 }
                    return try ScreenImage(TestImages.screenImage())
                }]
            },
            onTurn: { pipeline.sealOverdue() },
            sink: { pipeline.submit($0) },
            onInterruption: { _ in Issue.record("The display should stay available") }
        )
        let origin = clock.now
        try await recorder.start(CaptureConfiguration(interval: 3600))
        // Wait for storage without closing this display's file.
        await pipeline.sealChunks(except: [1])
        await indexer.drain()
        #expect(await reader.readings == 1)
        #expect(try await library.textProgress() == (read: 0, total: 1))
        let movie = try #require(try library.unsealedChunks().first)
        for seconds in [298, 300, 302] {
            clock.advance(to: origin.advanced(by: .seconds(seconds)))
            for image in await recorder.takeImages().values { await image.value }
            await pipeline.sealChunks(except: [1])
            #expect(try await library.framesAwaitingText(limit: 1).count == (seconds < 300 ? 0 : 1))
        }
        await recorder.stop()
        #expect(images.withLock { $0 } == 4)
        #expect(try await library.identifierSeeds().chunk == movie.id)
        let url = library.location.chunkURL(relativePath: movie.relativePath)
        #expect(try await ChunkRecovery.measure(url).frameCount == 1)
        #expect(try await library.textProgress() == (read: 0, total: 1))
        #expect(await reader.readings == 1)
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.readings == 2)
        #expect(try await library.search(SearchQuery(text: "Recovered")).count == 1)
        #expect(try await library.textProgress() == (read: 1, total: 1))
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func aScheduledReadCanRecoverWhileCaptureCannotRestart() async throws {
        let clock = TestClock()
        let origin = clock.now
        var system = SystemSources.test(clock: clock)
        let offline = Mutex(false)
        system.screen.displays = { _ in
            if offline.withLock({ $0 }) { throw Offline() }
            return [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }]
        }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let defaults = try #require(UserDefaults(suiteName: "TextIndexerTests-\(UUID().uuidString)"))
        let preferences = Preferences(defaults: defaults)
        preferences.captureInterval = 3600
        let permissions = await PermissionMonitor(system: system.permissions, workspace: system.announcements.workspace, clock: clock)
        let controller = CaptureController(
            library: library, seeds: try await library.identifierSeeds(), preferences: preferences, permissions: permissions,
            screen: system.screen, announcements: system.announcements, clock: clock, textReader: Reader(failures: [Offline()]),
            stateBox: CaptureStateBox(), counterparts: { _ in [] }, onStateChange: {}, frontWindow: { _, _ in Task { .observed(nil) } }
        )
        await controller.restart(after: .zero).value
        await controller.finishFrameInWork()
        #expect(try await library.textProgress() == (read: 0, total: 1))
        clock.advance(to: origin.advanced(by: .seconds(299)))
        offline.withLock { $0 = true }
        await controller.restart(after: .zero).value
        #expect(controller.state == .couldNotStart)
        clock.advance(to: origin.advanced(by: .seconds(300)))
        let cancelled = Task { await controller.readWaitingFrames { false } }
        cancelled.cancel()
        #expect(!(await cancelled.value))
        #expect(!(await controller.readWaitingFrames { true }))
        #expect(try library.unsealedChunks().count == 1)
        #expect(await controller.readWaitingFrames { false })
        #expect(try library.unsealedChunks().isEmpty)
        #expect(try await library.textProgress() == (read: 1, total: 1))
        await controller.shutDown()
        try await library.close()
    }

    /// Frames let go while the reader was busy are read from their chunk once it is sealed,
    /// without the system's scheduler.
    @Test(.timeLimit(.minutes(1))) func framesLetGoAreReadOnceTheirChunkIsSealed() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let (starts, started) = AsyncStream.makeStream(of: Void.self)
        let (releases, release) = AsyncStream.makeStream(of: Void.self)
        let reader = PreparingReader(start: started, compilation: Task { for await _ in releases { break } }, reads: true)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: reader)
        let pipeline = CapturePipeline(
            library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: TestClock(),
            chunkWasSealed: { indexer.chunkWasSealed(startingAt: $0) }
        ) { _, _ in Task { .observed(nil) } }
        let image = TestImages.pixelBuffer(lines: ["Page"], width: 640, height: 360)
        // The first is in work until the reader is ready; of the others only three are held.
        for index in 0..<6 {
            pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: start.addingTimeInterval(Double(index) * 2)))
            if index == 0 { for await _ in starts { break } }
            await pipeline.sealChunks(except: [1])
        }
        await pipeline.seal()
        #expect(try await library.textProgress() == (read: 0, total: 6))
        release.finish()
        while try await library.textProgress().read < 6 { try await Task.sleep(for: .milliseconds(1)) }
        await indexer.drain()
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func failureBeforeTheFirstAttemptLeavesTheFrameUntried() async throws {
        let reader = Reader(preparationFailures: 1, failures: [])
        let (library, indexer) = try await capture(1, reader: reader)
        #expect(try await library.moment(at: start, reach: 1).frame?.textState == .notRead)
        #expect(await reader.readings == 0)
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.preparations == 2)
        #expect(try await library.textProgress() == (read: 1, total: 1))
    }

    @Test(.timeLimit(.minutes(1))) func repeatedFailuresDeferCaptureButSearchRetriesThePendingFramesAtOnce() async throws {
        // A successful warm-up between failed frames does not mean the reader has recovered.
        let reader = Reader(failures: [Offline(), Offline()])
        let (library, indexer) = try await capture(3, reader: reader)
        #expect(!(await indexer.readWaitingFrames()))
        #expect(await reader.readings == 2)
        #expect(await reader.preparations == 2)
        #expect(try await library.moment(at: start, reach: 1).frame?.textState == .unfinished)
        #expect(try await library.moment(at: start.addingTimeInterval(4), reach: 1).frame?.textState == .notRead)
        #expect(await indexer.raise(since: start))
        indexer.lower()
        #expect(await reader.preparations == 3)
        #expect(await reader.readings == 5)
        #expect(try await library.textProgress() == (read: 3, total: 3))
        #expect(try await library.moment(at: start, reach: 1).frame?.text?.passages.map(\.text) == ["Recovered"])
    }

    @Test(.timeLimit(.minutes(1))) func theNextScheduledRunAfterTheDelayClearsTheBacklog() async throws {
        let reader = Reader(failures: [Offline(), Offline()])
        let clock = TestClock()
        let (library, indexer) = try await capture(5, reader: reader, clock: clock)
        #expect(!(await indexer.readWaitingFrames()))
        #expect(await reader.readings == 2)
        let tick = Task { try await clock.sleep(for: .seconds(4)) }
        await clock.advance(by: .seconds(4))
        try await tick.value
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.readings == 7)
        #expect(try await library.textProgress() == (read: 5, total: 5))
    }

    @Test(.timeLimit(.minutes(1))) func oneFailedFrameDoesNotEndTheRunOrRepeatWithinIt() async throws {
        let (library, _) = try await capture(3, reader: Reader(failures: []))
        let other = Reader(provenance: "replacement", failures: [Offline()])
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: other)
        #expect(!(await indexer.readWaitingFrames()))
        #expect(await other.readings == 3)
        #expect(try await library.textProgress() == (read: 2, total: 3))
        #expect(await indexer.readWaitingFrames())
        #expect(await other.readings == 4)
        #expect(try await library.textProgress() == (read: 3, total: 3))
    }

    @Test(.timeLimit(.minutes(1))) func aTimeoutEndsTheRunEvenIfTheRequestHasAlreadyReturned() async throws {
        let (library, _) = try await capture(3, reader: Reader(failures: []))
        let reader = Reader(provenance: "replacement", failures: [TimeLimit.Exceeded()])
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: reader)
        #expect(!(await indexer.readWaitingFrames()))
        #expect(await reader.readings == 1)
        #expect(await indexer.readWaitingFrames())
        #expect(try await library.textProgress() == (read: 3, total: 3))
    }

    @Test(.timeLimit(.minutes(1))) func anEmptyMovieKeepsItsEarlierTextAndDoesNotBlockOtherMovies() async throws {
        let (library, _) = try await capture(2, reader: Reader(failures: []))
        let later = start.addingTimeInterval(2)
        let frame = try #require(try await library.moment(at: later, reach: 1).frame)
        try Data().write(to: library.location.chunkURL(relativePath: frame.reference.chunkRelativePath))
        let reader = Reader(provenance: "replacement", failures: [])
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: reader)
        #expect(await indexer.readWaitingFrames())
        let missing = try #require(try await library.moment(at: later, reach: 1).frame)
        #expect(missing.textState == .unreadable)
        #expect(missing.text?.passages.map(\.text) == ["Recovered"])
        #expect(try await library.moment(at: start, reach: 1).frame?.textState == .read)
        #expect(await reader.readings == 1)
    }

    /// A movie that cannot be opened for the moment keeps its frames waiting, and they are read once it opens again.
    @Test(.timeLimit(.minutes(1))) func aMovieThatCannotBeOpenedForTheMomentIsReadLater() async throws {
        let (library, _) = try await capture(2, reader: Reader(failures: []), retryInterval: .zero)
        let later = start.addingTimeInterval(2)
        let frame = try #require(try await library.moment(at: later, reach: 1).frame)
        let path = library.location.chunkURL(relativePath: frame.reference.chunkRelativePath).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        let reader = Reader(provenance: "replacement", failures: [])
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: reader)
        #expect(!(await indexer.readWaitingFrames()))
        #expect(await reader.readings == 1)
        #expect(try await library.moment(at: later, reach: 1).frame?.textState == .notRead)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.readings == 2)
        #expect(try await library.moment(at: later, reach: 1).frame?.textState == .read)
    }

    /// While no movie can be decoded, as when the decoder is away for a while, a failure says nothing about the movie:
    /// however long it lasts and however often the movies are tried, no frame is given up.
    @Test(.timeLimit(.minutes(1))) func noFrameIsGivenUpWhileNoMovieCanBeDecoded() async throws {
        let (library, _) = try await capture(2, reader: Reader(failures: []), retryInterval: .zero)
        var paths: [String] = []
        for index in 0..<2 {
            let frame = try #require(try await library.moment(at: start.addingTimeInterval(Double(index) * 2), reach: 1).frame)
            paths.append(library.location.chunkURL(relativePath: frame.reference.chunkRelativePath).path)
        }
        for path in paths { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path) }
        defer { for path in paths { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) } }
        let reader = Reader(provenance: "replacement", failures: [])
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: reader)
        for _ in 0..<6 { #expect(!(await indexer.readWaitingFrames())) }
        #expect(await reader.readings == 0)
        #expect(try await library.framesAwaitingText(limit: 10).count == 1)
        #expect(try await library.framesAwaiting(since: start).text == 2)
        for path in paths { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.readings == 2)
        #expect(try await library.textProgress() == (read: 2, total: 2))
    }

    @Test(.timeLimit(.minutes(1))) func anInterruptedRereadingPreservesTheEarlierText() async throws {
        let (library, _) = try await capture(1, reader: Reader(failures: []))
        let other = Reader(provenance: "replacement", failures: [Offline()])
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: other)
        #expect(!(await indexer.readWaitingFrames()))
        let frame = try #require(try await library.moment(at: start, reach: 1).frame)
        #expect(frame.textState == .unfinished)
        #expect(frame.text?.passages.map(\.text) == ["Recovered"])
        #expect(await indexer.readWaitingFrames())
    }

    @Test(.timeLimit(.minutes(1))) func slowImagesDoNotDeferTheNextFrameOrReloadTheReader() async throws {
        let reader = Reader(failures: [TimeLimit.Exceeded(), TimeLimit.Exceeded()])
        let (library, indexer) = try await capture(3, reader: reader)
        #expect(await reader.preparations == 1)
        #expect(try await library.textProgress() == (read: 1, total: 3))
        #expect(await indexer.readWaitingFrames())
        #expect(try await library.textProgress() == (read: 3, total: 3))
    }

    @Test(.timeLimit(.minutes(1))) func cancellationByTheServiceStopsTheBatchInsteadOfImmediatelyReadingTheSameFrame() async throws {
        let reader = Reader(failures: [TimeLimit.Exceeded(), CancellationError()])
        let (library, indexer) = try await capture(1, reader: reader)
        #expect(!(await indexer.readWaitingFrames()))
        #expect(await reader.readings == 2)
        #expect(try await library.moment(at: start, reach: 1).frame?.textState == .unfinished)
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.preparations == 2)
    }
}
