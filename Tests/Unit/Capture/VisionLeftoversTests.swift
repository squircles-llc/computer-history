import Dispatch
import Foundation
import Synchronization
import Testing
@testable import App

/// When Vision is told to let go of its text reader, and that this frees what it leaves.
@Suite(.timeLimit(.minutes(5))) struct VisionLeftoversTests {
    /// What happened, in order.
    private final class Record: Sendable {
        let events = Mutex<[String]>([])
        func add(_ event: String) { events.withLock { $0.append(event) } }
        var all: [String] { events.withLock { $0 } }
    }

    private let clock = TestClock()
    private let record = Record()

    /// Leftovers whose clearing is recorded and then told to the stream.
    private func leftovers() -> (VisionLeftovers, AsyncStream<Void>.Iterator) {
        let (cleared, clearing) = AsyncStream.makeStream(of: Void.self)
        return (VisionLeftovers(clock: clock) { [record] in record.add("cleared"); clearing.yield() }, cleared.makeAsyncIterator())
    }

    @Test func readingsAreClearedUpAfterOnceEachInterval() async {
        var (leftovers, clearings) = leftovers()
        for _ in 0..<3 { await leftovers.whileReading {} }
        #expect(record.all.isEmpty)
        await clock.advance(by: VisionLeftovers.interval)
        await clearings.next()
        // This request waits for the clearing to end, and the next clearing is for it: were
        // one scheduled for each of the readings before, there would be more by now.
        await leftovers.whileReading { record.add("read") }
        await clock.advance(by: VisionLeftovers.interval)
        await clearings.next()
        await leftovers.whileReading {}
        #expect(record.all == ["cleared", "read", "cleared"])
    }

    /// The requests of a frame read at once overlap, so the clearing waits for the last.
    @Test func aClearingWaitsForEveryRequestThatRuns() async {
        var (leftovers, clearings) = leftovers()
        await leftovers.whileReading {}
        await leftovers.whileReading {
            await leftovers.whileReading {
                // Due while two requests run.
                await clock.advance(by: VisionLeftovers.interval)
                while !leftovers.isDue { await Task.yield() }
                record.add("first ends")
            }
            #expect(leftovers.isDue)
            record.add("second ends")
        }
        await clearings.next()
        #expect(record.all == ["first ends", "second ends", "cleared"])
    }

    @Test func aRequestWaitsForTheClearing() async {
        let (begun, beginning) = AsyncStream.makeStream(of: Void.self)
        let goesOn = DispatchSemaphore(value: 0)
        let leftovers = VisionLeftovers(clock: clock) { [record] in
            beginning.yield()
            goesOn.wait()
            record.add("cleared")
        }
        await leftovers.whileReading {}
        await clock.advance(by: VisionLeftovers.interval)
        var beginnings = begun.makeAsyncIterator()
        await beginnings.next()
        async let reading: Void = leftovers.whileReading { [record] in record.add("read") }
        while leftovers.waitingRequests == 0 { await Task.yield() }
        #expect(record.all.isEmpty)
        goesOn.signal()
        await reading
        #expect(record.all == ["cleared", "read"])
    }

    /// A request that fails has loaded the models all the same.
    @Test func aRequestThatFailsIsClearedUpAfter() async {
        struct Failed: Error {}
        var (leftovers, clearings) = leftovers()
        await #expect(throws: Failed.self) { try await leftovers.whileReading { throw Failed() } }
        await clock.advance(by: VisionLeftovers.interval)
        await clearings.next()
        #expect(record.all == ["cleared"])
    }

    /// Vision may hang when told to let go of its reader; reading goes on.
    @Test func aClearingThatHangsHoldsNoRequestForLong() async {
        let goesOn = DispatchSemaphore(value: 0)
        let (begun, beginning) = AsyncStream.makeStream(of: Void.self)
        let leftovers = VisionLeftovers(clock: clock) {
            beginning.yield()
            goesOn.wait()
        }
        await leftovers.whileReading {}
        await clock.advance(by: VisionLeftovers.interval)
        var beginnings = begun.makeAsyncIterator()
        await beginnings.next()
        async let reading: Void = leftovers.whileReading { [record] in record.add("read") }
        while leftovers.waitingRequests == 0 { await Task.yield() }
        await clock.advance(by: VisionLeftovers.clearingTimeLimit)
        await reading
        #expect(record.all == ["read"])
        // The next is due, and is not begun while the first hangs.
        await clock.advance(by: VisionLeftovers.interval)
        while !leftovers.isDue { await Task.yield() }
        await leftovers.whileReading {}
        #expect(leftovers.isDue)
        goesOn.signal()
        // Once it has ended, a reading is followed by the one that is due.
        while leftovers.isDue {
            await Task.yield()
            await leftovers.whileReading {}
        }
        await beginnings.next()
        goesOn.signal()
    }

    /// Vision leaves memory behind each time it unloads its models, a few seconds after a
    /// reading in the background, and frees it when told to let go of its readers. The text
    /// read after that is the same. It counts what the whole process holds, so it runs only
    /// alone, when `VISION_LEFTOVERS` is set.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VISION_LEFTOVERS"] != nil)) func clearingLeavesNothingOfVisionInMemory() async throws {
        // A page of lines: Vision runs fewer models on a small picture, and those leave nothing.
        let buffer = TestImages.pixelBuffer(lines: (1...10).map { "Flight confirmation \($0) of the quarterly budget review" })
        let recognizer = TextRecognizer()
        let limit = TimeLimit.Bound(duration: TextIndexer.recognitionTimeLimit, clock: ContinuousClock())
        // Nothing waits for the task itself, which would raise it to the priority of the test,
        // at which a frame is read with the other of Vision's APIs.
        let read: @Sendable () async throws -> [String] = {
            try await withCheckedThrowingContinuation { continuation in
                Task.detached(priority: .utility) {
                    do {
                        let lines = try await recognizer.read(buffer, after: nil, noise: 0, limit: limit).content.lines
                        continuation.resume(returning: lines.map(\.text))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        try await recognizer.prepare()
        let first = try await read()
        for _ in 0..<4 {
            try await Task.sleep(for: .seconds(7))
            _ = try await read()
        }
        try await Task.sleep(for: .seconds(7))
        #expect(try Self.leftoversInMemory() > 0, "Vision leaves nothing behind any more: VisionLeftovers may no longer be needed")
        VisionLeftovers.releaseVisionsReaders()
        try await Task.sleep(for: .seconds(1))
        #expect(try Self.leftoversInMemory() == 0)
        #expect(try await read() == first)
    }

    /// The pieces of memory that count as this process's and are mapped nowhere.
    private static func leftoversInMemory() throws -> Int {
        let footprint = Process(), output = Pipe()
        footprint.executableURL = URL(filePath: "/usr/bin/footprint")
        footprint.arguments = ["-p", "\(ProcessInfo.processInfo.processIdentifier)"]
        footprint.standardOutput = output
        footprint.standardError = FileHandle.nullDevice
        try footprint.run()
        let report = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        footprint.waitUntilExit()
        try #require(report.contains("Footprint:"))
        guard let line = report.split(separator: "\n").first(where: { $0.hasSuffix("Owned physical footprint (unmapped)") }) else { return 0 }
        return try #require(line.replacing("Owned physical footprint (unmapped)", with: "").split(separator: " ").last.flatMap { Int($0) })
    }
}
