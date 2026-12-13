import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import App

/// Exercise the real queue, chunk decoder and library. The reader remembers
/// which previous image was supplied instead of asking Vision to read it.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct TextIndexerResumeTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private final class Record: Sendable {
        let number: Int
        init(_ number: Int) { self.number = number }
    }

    private actor Reader: TextReader {
        let provenance = "test"
        private weak var indexer: TextIndexer?
        private let interrupt: Set<Int>
        enum ExtraCapture { case queuedDisplay, later }
        private let extra: ExtraCapture?
        private let betweenRequests: Bool
        private(set) var capturesBeforeCompletion = [Int]()
        private let duringCapture: @Sendable (TimeLimit.Bound) async throws -> Void
        private(set) var previous: [Int?] = []
        private(set) var retainedDuringCapture: [Bool] = []
        private weak var last: Record?
        var holdsRecord: Bool { last != nil }

        init(interrupt: Set<Int>, extra: ExtraCapture? = nil, betweenRequests: Bool = false, duringCapture: @escaping @Sendable (TimeLimit.Bound) async throws -> Void = { _ in }) {
            self.interrupt = interrupt
            self.betweenRequests = betweenRequests
            self.extra = extra
            self.duringCapture = duringCapture
        }

        func makeIndexer(in library: Library, clock: TestClock = TestClock()) async throws -> TextIndexer {
            // These frames are still being captured. Only sealed movies are
            // candidates for the stored work that they interrupt.
            let start = Date(timeIntervalSinceReferenceDate: 800_000_100)
            try await library.insert(ChunkRecord(id: 2, relativePath: "new.mov", displayID: 1, width: 320, height: 192, startDate: start))
            let frames = interrupt.sorted() + (extra == .later ? [5] : [])
            for (index, number) in frames.enumerated() {
                try await library.insert(FrameRecord(
                    id: Int64(100 + number), date: start + Double(index), chunkID: 2, chunkIndex: index, windowSpanID: nil
                ))
            }
            if extra == .queuedDisplay {
                try await library.insert(ChunkRecord(id: 3, relativePath: "other.mov", displayID: 2, width: 320, height: 192, startDate: start))
                try await library.insert(FrameRecord(id: 105, date: start, chunkID: 3, chunkIndex: 0, windowSpanID: nil))
            }
            let indexer = TextIndexer(library: library, clock: clock, reader: self)
            self.indexer = indexer
            return indexer
        }

        func prepare() {}

        func read(_ pixels: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) async throws -> FrameText {
            if noise == 0 {
                #expect(earlier?.record == nil)
                #expect(checkpoint == nil)
                retainedDuringCapture.append(holdsRecord)
                if extra == .later, retainedDuringCapture.count == 1 {
                    indexer?.enqueue(frameID: 105, displayID: 1, pixelBuffer: pixels)
                }
                try await duringCapture(limit)
                return FrameText(content: FrameContent(lines: []), record: nil)
            }
            previous.append((earlier?.record as? Record)?.number)
            let number = previous.count
            let record = Record(number)
            last = record
            if interrupt.contains(number) {
                // The next capture arrives during recognition. Enqueue it before
                // returning so the stored batch must yield before its next frame.
                indexer?.enqueue(frameID: Int64(100 + number), displayID: 1, pixelBuffer: pixels)
                if extra == .queuedDisplay {
                    indexer?.enqueue(frameID: 105, displayID: 2, pixelBuffer: pixels)
                }
            }
            if betweenRequests {
                try await checkpoint?()
                capturesBeforeCompletion.append(retainedDuringCapture.count)
            }
            let lines = number.isMultiple(of: 2) ? [] : [
                FrameContent.Line(text: "Page \(number)", box: CGRect(x: 0, y: 0, width: 1, height: 1))
            ]
            return FrameText(content: FrameContent(lines: lines), record: record)
        }
    }

    private func makeLibrary(count: Int = 4, lastWindow: Bool = false, commitInterval: Duration? = Library.standardCommitInterval) async throws -> Library {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library"))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"), commitInterval: commitInterval)
        if lastWindow {
            try await library.insert(frontWindow(
                id: 1, bundleID: "excluded", appName: "Excluded", windowTitle: nil, url: nil,
                displayID: 1, startDate: start + Double(count), endDate: start + Double(count + 1)
            ))
        }
        let record = ChunkRecord(id: 1, relativePath: location.chunkRelativePath(id: 1, startDate: start), displayID: 1, width: 320, height: 192, startDate: start)
        try await library.insert(record)
        let writer = try await ChunkWriter(url: location.chunkURL(relativePath: record.relativePath), width: record.width, height: record.height)
        for number in 1...count {
            let index = try await writer.append(TestImages.pixelBuffer(lines: ["Page \(number)"], width: record.width, height: record.height))
            try await library.insert(FrameRecord(
                id: Int64(number), date: start + Double(number), chunkID: 1, chunkIndex: index,
                windowSpanID: lastWindow && number == count ? 1 : nil
            ))
        }
        let bytes = try await writer.finish()
        try await library.sealChunk(id: 1, frameCount: count, byteCount: bytes)
        return library
    }

    @Test(arguments: [false, true]) func aFailedReplacementCommitStopsTheRun(raised: Bool) async throws {
        actor BlankReader: TextReader {
            let provenance = "replacement"
            private(set) var calls = 0
            func prepare() {}
            func read(
                _ pixels: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8,
                limit: TimeLimit.Bound, checkpoint: Checkpoint?
            ) throws -> FrameText {
                calls += 1
                // Bound a regression that keeps selecting the rolled-back row.
                guard calls <= 2 else { throw TimeLimit.Exceeded() }
                return FrameText(content: FrameContent(lines: []), record: nil)
            }
        }

        let library = try await makeLibrary(count: 1, commitInterval: nil)
        let prior = TextReading(source: .recognition, passages: [.init(part: .elsewhere, text: "lapwing")])
        try await library.setReading(prior, forFrame: 1)
        try await library.commit()
        let database = try SQLiteDatabase.beside(library)
        // The update succeeds. Only committing the batch can fail.
        try database.execute("""
            CREATE TABLE trap (bad INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER refuse AFTER UPDATE OF readingID ON frame BEGIN INSERT INTO trap VALUES (-1); END;
            """)
        let reader = BlankReader()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: reader)
        func run() async -> Bool {
            if !raised { return await indexer.readWaitingFrames() }
            defer { indexer.lower() }
            return await indexer.raise(since: start)
        }
        #expect(!(await run()))
        try #require(await reader.calls == 1)
        #expect(try await library.framesAwaitingText(limit: 1).map(\.frame.id) == [1])
        #expect(try await library.search(SearchQuery(text: "lapwing")).compactMap(\.frame?.id) == [1])
        try await library.commit()
        try database.execute("DROP TRIGGER refuse")
        #expect(await run())
        #expect(await reader.calls == 2)
        #expect(try await library.framesAwaitingText(limit: 1).isEmpty)
        #expect(try await library.search(SearchQuery(text: "lapwing")).isEmpty)
        try await library.close()
    }

    @Test(arguments: [false, true]) func onlyBackgroundWorkYieldsBetweenRequests(raised: Bool) async throws {
        let library = try await makeLibrary()
        let reader = Reader(interrupt: [1, 2], betweenRequests: true)
        let indexer = try await reader.makeIndexer(in: library)
        if raised {
            #expect(await indexer.raise(since: start))
            indexer.lower()
        } else {
            #expect(await indexer.readWaitingFrames())
        }
        #expect(await reader.capturesBeforeCompletion == (raised ? [0, 1, 2, 2] : [1, 2, 2, 2]))
        #expect(await reader.previous == [nil, 1, 2, 3])
        #expect(try await library.textProgress() == (read: 6, total: 6))
    }

    @Test func eachRequestYieldsAtMostOneTurnEvenIfCapturesKeepArriving() async throws {
        let library = try await makeLibrary()
        let reader = Reader(interrupt: [1], extra: .later, betweenRequests: true)
        let indexer = try await reader.makeIndexer(in: library)
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.capturesBeforeCompletion == [1, 2, 2, 2])
        #expect(await reader.previous == [nil, 1, 2, 3])
        #expect(try await library.textProgress() == (read: 6, total: 6))
    }

    @Test func cancellationDuringACaptureLeavesTheInterruptedFrameUnread() async throws {
        let library = try await makeLibrary()
        let (starts, started) = AsyncStream.makeStream(of: Void.self)
        let (end, finish) = AsyncStream.makeStream(of: Void.self)
        defer { finish.finish() }
        let reader = Reader(interrupt: [1], betweenRequests: true) { _ in
            started.yield()
            for await _ in end { break }
            try Task.checkCancellation()
        }
        let indexer = try await reader.makeIndexer(in: library)
        let reading = Task { await indexer.readWaitingFrames() }
        for await _ in starts { break }
        indexer.giveUpWaitingFrames()
        #expect(!(await reading.value))
        await indexer.drain()
        #expect(try await library.textProgress() == (read: 0, total: 5))
        #expect(!(await reader.holdsRecord))
    }

    @Test(arguments: [false, true]) func aFailedCaptureDoesNotConsumeARetryOfTheInterruptedFrame(repeated: Bool) async throws {
        struct Offline: Error {}
        let library = try await makeLibrary()
        let reader = Reader(interrupt: repeated ? [1, 2] : [1], betweenRequests: true) { _ in throw Offline() }
        let indexer = try await reader.makeIndexer(in: library)
        #expect(await indexer.readWaitingFrames() == !repeated)
        let stored = try await library.moment(at: start + 1, reach: 1).frame
        #expect(stored?.textState == (repeated ? .notRead : .read))
        #expect(await reader.previous == (repeated ? [nil, nil] : [nil, nil, 2, 3, 4]))
        // The timeline can inspect a captured frame once its movie is sealed.
        try await library.sealChunk(id: 2, frameCount: repeated ? 2 : 1, byteCount: 1)
        #expect(try await library.moment(at: start + 100, reach: 1).frame?.textState == .unfinished)
    }

    @Test(arguments: [true, false]) func aCaptureTimeoutStopsTheStoredRun(stillRunning: Bool) async throws {
        let library = try await makeLibrary(count: 2)
        let clock = TestClock()
        let (starts, started) = AsyncStream.makeStream(of: TimeLimit.Bound.self)
        let (finishes, finish) = AsyncStream.makeStream(of: Void.self)
        defer { finish.finish() }
        let request = Task { for await _ in finishes { break } }
        @Sendable func complete(_ limit: TimeLimit.Bound) async throws {
            finish.finish()
            while limit.hasWorkInFlight() {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let reader = Reader(interrupt: [1], betweenRequests: true) { limit in
            do {
                try await limit.run {
                    started.yield(limit)
                    await request.value
                }
            } catch {
                // Vision can return between the deadline and the library write.
                if !stillRunning { try await complete(limit) }
                throw error
            }
        }
        let indexer = try await reader.makeIndexer(in: library, clock: clock)
        let reading = Task { await indexer.readWaitingFrames() }
        var iterator = starts.makeAsyncIterator()
        let bound = try #require(await iterator.next())
        await clock.advance(by: bound.duration)
        #expect(!(await reading.value))
        #expect(bound.hasWorkInFlight() == stillRunning)
        #expect(await reader.previous == [nil])
        #expect(try await library.moment(at: start + 1, reach: 1).frame?.textState == .notRead)
        try await complete(bound)
        #expect(await indexer.readWaitingFrames())
        #expect(try await library.textProgress() == (read: 2, total: 3))
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        #expect(try await library.moment(at: start + 100, reach: 1).frame?.textState == .unfinished)
    }

    @Test(arguments: [false, true]) func capturesBetweenEveryPairStillNeedOnlyOneFullReading(raised: Bool) async throws {
        let library = try await makeLibrary()
        let reader = Reader(interrupt: [1, 2, 3])
        let indexer = try await reader.makeIndexer(in: library)
        if raised {
            #expect(await indexer.raise(since: start))
            indexer.lower()
        } else {
            #expect(await indexer.readWaitingFrames())
        }
        #expect(await reader.previous == [nil, 1, 2, 3])
        #expect(await reader.retainedDuringCapture == [true, true, true])
        #expect(try await library.textProgress() == (read: 7, total: 7))
        #expect(!(await reader.holdsRecord))
    }

    @Test(arguments: [false, true]) func capturesDoNotMoveTheEndOfTheBatch(interrupted: Bool) async throws {
        let library = try await makeLibrary(count: 61)
        let reader = Reader(interrupt: interrupted ? [1, 16, 39, 59, 60] : [])
        let indexer = try await reader.makeIndexer(in: library)
        #expect(await indexer.readWaitingFrames())
        let previous = await reader.previous
        let expected: [Int?] = [nil] + (1...59).map { $0 } + [nil]
        #expect(previous == expected)
        if interrupted {
            #expect(await reader.retainedDuringCapture == [true, true, true, true, false])
        }
    }

    @Test(arguments: [false, true]) func aGapStartsFreshOnlyAcrossAnInterruption(interrupted: Bool) async throws {
        let library = try await makeLibrary()
        let reader = Reader(interrupt: interrupted ? [1, 2] : [])
        try await library.prepareText(for: reader.provenance)
        try await library.setNoText(forFrame: 2)
        let indexer = try await reader.makeIndexer(in: library)
        #expect(await indexer.readWaitingFrames())
        let previous = await reader.previous
        #expect(previous == [nil, interrupted ? nil : 1, 2])
    }

    @Test func rewritingTheMovieInvalidatesTheReferenceEvenAtTheSameIndex() async throws {
        let library = try await makeLibrary(lastWindow: true)
        let before = try #require(try await library.frame(id: 2))
        let reader = Reader(interrupt: [1]) { _ in
            let deletion = await library.deleteRecordings(ofApps: ["excluded"])
            #expect(deletion.isComplete)
        }
        let indexer = try await reader.makeIndexer(in: library)
        #expect(await indexer.readWaitingFrames())
        let after = try #require(try await library.frame(id: 2))
        #expect(try await library.frame(id: 4) == nil)
        #expect(before.chunkIndex == after.chunkIndex)
        #expect(before.chunkRelativePath != after.chunkRelativePath)
        #expect(await reader.previous == [nil, nil, 2])
    }

    @Test func deferralReleasesTheReferenceAndANewRunStartsFresh() async throws {
        let library = try await makeLibrary()
        let stopped = Mutex(false)
        let reader = Reader(interrupt: [1]) { _ in stopped.withLock { $0 = true } }
        let indexer = try await reader.makeIndexer(in: library)
        #expect(!(await indexer.readWaitingFrames { stopped.withLock { $0 } }))
        #expect(!(await reader.holdsRecord))
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.previous == [nil, nil, 2, 3])
    }

    @Test(arguments: [false, true]) func theReferenceLastsThroughTheQueuedDisplaysOnly(queued: Bool) async throws {
        let library = try await makeLibrary()
        let reader = Reader(interrupt: [1], extra: queued ? .queuedDisplay : .later)
        let indexer = try await reader.makeIndexer(in: library)
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.retainedDuringCapture == [true, queued])
        #expect(await reader.previous == [nil, queued ? 1 : nil, 2, 3])
    }

    @Test func preparingTheReaderAgainStartsFresh() async throws {
        struct Offline: Error {}
        let library = try await makeLibrary()
        let reader = Reader(interrupt: [1]) { _ in throw Offline() }
        let indexer = try await reader.makeIndexer(in: library)
        #expect(await indexer.readWaitingFrames())
        #expect(await reader.previous == [nil, nil, 2, 3])
    }

    @Test(arguments: [false, true]) func aCancelledOrReplacedRaiseReleasesTheReference(replaced: Bool) async throws {
        let library = try await makeLibrary()
        let (started, startCapture) = AsyncStream.makeStream(of: Void.self)
        let (finish, endCapture) = AsyncStream.makeStream(of: Void.self)
        let reader = Reader(interrupt: [1]) { _ in
            startCapture.yield()
            for await _ in finish { break }
        }
        let indexer = try await reader.makeIndexer(in: library)
        let first = Task { await indexer.raise(since: start) }
        for await _ in started { break }
        #expect(await reader.holdsRecord)
        let second: Task<Bool, Never>?
        if replaced {
            second = Task { await indexer.raise(since: start) }
        } else {
            indexer.giveUpWaitingFrames()
            second = nil
        }
        #expect(!(await first.value))
        #expect(!(await reader.holdsRecord))
        endCapture.finish()
        if let second {
            #expect(await second.value)
        } else {
            #expect(await indexer.raise(since: start))
        }
        indexer.lower()
        #expect(await reader.previous == [nil, nil, 2, 3])
    }
}
