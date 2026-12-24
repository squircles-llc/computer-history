import Foundation
import Synchronization
import Testing
@testable import App

/// The order in which frames are worked on and the priority: the newest first, frames just
/// captured before the frames that wait in the library, at background priority, the frames
/// that wait at the priority of who asked; the frames since a time at user-initiated priority
/// while they are raised.
struct FrameWorkQueueTests {
    private static func name(of priority: TaskPriority) -> String {
        switch priority {
        case .background: "background"
        case .utility: "utility"
        case .userInitiated: "user-initiated"
        default: "another"
        }
    }

    /// Stands for the library's waiting frames and writes down what was done, in order.
    private final class Work: Sendable {
        let waitingCount: Mutex<Int>
        let done = Mutex<[String]>([])

        init(waitingCount: Int) {
            self.waitingCount = Mutex(waitingCount)
        }

        func doBatch(limit: Int, shouldStop: @Sendable () -> Bool, then: (() -> Void)? = nil) -> FrameWorkQueue<String>.BatchOutcome {
            guard waitingCount.withLock({ $0 }) > 0 else { return .finished }
            for _ in 0..<limit {
                guard !shouldStop() else { return .continuing }
                let left = waitingCount.withLock { count -> Int in
                    count -= 1
                    return count
                }
                done.withLock { $0.append("waiting") }
                then?()
                if left == 0 { break }
            }
            return .continuing
        }
    }

    @Test(.timeLimit(.minutes(1))) func successiveModelFailuresBackOffAndARealFrameEndsTheDelay() async throws {
        let clock = TestClock()
        let queue = FrameWorkQueue<Int>(maximumCapturedCount: 3, clock: clock)
        let attempts = Mutex<[Int]>([])
        queue.start(captured: { [weak queue] frame in
            attempts.withLock { $0.append(frame) }
            queue?.modelFailed()
        }, waiting: { [weak queue] _, batch, _ in
            #expect(batch.since != nil)
            queue?.modelSucceeded()
            return .finished
        })
        // Ten minutes of capture at one frame every two seconds, even during a lasting outage.
        for seconds in stride(from: 0, to: 600, by: 2) {
            queue.enqueue(seconds)
            await queue.drain()
            let tick = Task { try await clock.sleep(for: .seconds(2)) }
            await clock.advance(by: .seconds(2))
            try await tick.value
        }
        #expect(attempts.withLock { $0 } == [0, 2, 6, 14, 30, 62, 122, 182, 242, 302, 362, 422, 482, 542])
        #expect(!(await queue.doWaitingFrames(shouldDefer: { false })))
        #expect(await queue.raise(since: .distantPast))
        queue.lower()
        queue.enqueue(600)
        await queue.drain()
        queue.enqueue(602)
        await queue.drain()
        #expect(attempts.withLock { Array($0.suffix(2)) } == [600, 602])
    }

    @Test(.timeLimit(.minutes(1))) func delaysReleaseNewFramesEvenWhileRaisedAndEndOnGivingUp() async {
        let queue = FrameWorkQueue<Int>(maximumCapturedCount: 2, clock: TestClock())
        let done = Mutex<[Int]>([])
        queue.start(captured: { frame in done.withLock { $0.append(frame) } }, waiting: { [weak queue] _, _, _ in
            queue?.modelFailed()
            queue?.modelFailed()
            queue?.enqueue(1)
            return .failed
        })
        #expect(!(await queue.raise(since: .distantPast)))
        await queue.drain()
        queue.giveUp()
        queue.lower()
        queue.enqueue(2)
        await queue.drain()
        #expect(done.withLock { $0 } == [2])
    }

    @Test(.timeLimit(.minutes(1))) func waitingFramesAreDoneUntilNoneIsLeft() async {
        let work = Work(waitingCount: 150)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { _ in }, waiting: { limit, _, shouldStop in work.doBatch(limit: limit, shouldStop: shouldStop) })
        #expect(await queue.doWaitingFrames(shouldDefer: { false }))
        #expect(work.waitingCount.withLock { $0 } == 0)
        #expect(work.done.withLock { $0.count } == 150)
    }

    @Test(.timeLimit(.minutes(1))) func framesJustCapturedComeFirst() async {
        let work = Work(waitingCount: 5)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        let isCaptureDone = Mutex(false)
        queue.start(
            captured: { name in work.done.withLock { $0.append(name) } },
            waiting: { limit, _, shouldStop in
                work.doBatch(limit: limit, shouldStop: shouldStop) {
                    // A frame is captured while the first waiting frame is done.
                    if !isCaptureDone.withLock({ $0 }) {
                        isCaptureDone.withLock { $0 = true }
                        queue.enqueue("captured")
                    }
                }
            }
        )
        #expect(await queue.doWaitingFrames(shouldDefer: { false }))
        #expect(work.done.withLock { $0 } == ["waiting", "captured", "waiting", "waiting", "waiting", "waiting"])
    }

    /// Indexing gives way to everything else: a frame just captured is done at background
    /// priority, whatever the priority of capture. The frames that wait are done at the
    /// priority of who asked for them, as a wait raises what it waits for: the system's
    /// scheduler asks at background priority. The test hears of the captured frame done
    /// through a stream, since draining would raise it.
    @Test(.timeLimit(.minutes(1))) func capturedFramesAreDoneAtBackgroundPriorityAndWaitingOnesAtTheAskers() async {
        let priorities = Mutex<[String: TaskPriority]>([:])
        let isWaitingDone = Mutex(false)
        let (capturedDone, doneCapturing) = AsyncStream.makeStream(of: Void.self)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(
            captured: { _ in
                priorities.withLock { $0["captured"] = Task.currentPriority }
                doneCapturing.yield()
            },
            waiting: { _, batch, _ in
                guard !isWaitingDone.withLock({ $0 }) else { return .finished }
                isWaitingDone.withLock { $0 = true }
                priorities.withLock { $0["waiting"] = Task.currentPriority }
                #expect(batch.since == nil)
                return .continuing
            }
        )
        // Enqueued from a higher priority, as capture does, and asked from one too. The task
        // that asks is raised by the test's wait, so its priority is read when it asks.
        let asker = await Task(priority: .utility) {
            queue.enqueue("captured")
            for await _ in capturedDone { break }
            let asker = Task.currentPriority
            #expect(await queue.doWaitingFrames(shouldDefer: { false }))
            return asker
        }.value
        #expect(asker > .background)
        #expect(priorities.withLock { $0 } == ["captured": .background, "waiting": asker])
    }

    /// Of the frames just captured the newest is done first, and when more come than are
    /// held, the oldest is let go: it stays waiting in the library.
    @Test(.timeLimit(.minutes(1))) func theNewestCapturedFramesAreHeldAndDoneFirst() async {
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let (releases, release) = AsyncStream.makeStream(of: Void.self)
        let done = Mutex<[String]>([])
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 2, clock: TestClock())
        queue.start(captured: { name in
            if name == "first" {
                start.yield()
                for await _ in releases { break }
            }
            done.withLock { $0.append(name) }
        }, waiting: { _, _, _ in .finished })
        queue.enqueue("first")
        for await _ in starts { break }
        for name in ["second", "third", "fourth"] { queue.enqueue(name) }
        release.yield()
        await queue.drain()
        #expect(done.withLock { $0 } == ["first", "fourth", "third"])
    }

    /// While raised, the frames captured since the raise's time are done at user-initiated priority:
    /// those that wait in the library, without being asked for, and those just captured.
    @Test(.timeLimit(.minutes(1))) func aRaiseDoesTheFramesSinceItsTimeAtUtilityPriority() async {
        let date = Date(timeIntervalSinceReferenceDate: 1000)
        let done = Mutex<[String]>([])
        let waitingCount = Mutex(2)
        let (capturedDone, doneCapturing) = AsyncStream.makeStream(of: Void.self)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(
            captured: { name in
                done.withLock { $0.append("\(name) at \(Self.name(of: Task.currentPriority))") }
                doneCapturing.yield()
            },
            waiting: { _, batch, _ in
                #expect(batch.since == date)
                let left = waitingCount.withLock { count -> Int in
                    count -= 1
                    return count
                }
                guard left >= 0 else { return .finished }
                done.withLock { $0.append("waiting at \(Self.name(of: Task.currentPriority))") }
                return .continuing
            }
        )
        #expect(await queue.raise(since: date))
        queue.enqueue("captured")
        await queue.drain()
        queue.lower()
        queue.enqueue("later")
        // Heard through the stream: draining would raise the frame.
        var captured = capturedDone.makeAsyncIterator()
        _ = await captured.next()
        _ = await captured.next()
        #expect(done.withLock { $0 } == ["waiting at user-initiated", "waiting at user-initiated", "captured at user-initiated", "later at background"])
    }

    /// The frame in work when the raise begins is in the way of the raised frames, or one of them.
    @Test(.timeLimit(.minutes(1))) func aRaiseRaisesTheFrameInWork() async {
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let done = Mutex<[String]>([])
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { _ in
            let before = Task.currentPriority
            start.yield()
            // The frame in work goes on until it is raised; the test's time limit ends it if it never is.
            while Task.currentPriority == before { try? await Task.sleep(for: .milliseconds(1)) }
            done.withLock { $0.append("from \(Self.name(of: before)) to \(Self.name(of: Task.currentPriority))") }
        }, waiting: { _, _, _ in .finished })
        queue.enqueue("captured")
        for await _ in starts { break }
        #expect(await queue.raise(since: .now))
        #expect(done.withLock { $0 } == ["from background to user-initiated"])
    }

    @Test(.timeLimit(.minutes(1))) func aCaptureDuringAnOpenSearchRaisesTheStoredFrameInItsWay() async {
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        let (results, report) = AsyncStream.makeStream(of: Bool.self)
        queue.start(captured: { _ in
            #expect(Task.currentPriority == .userInitiated)
        }, waiting: { [weak queue] _, batch, _ in
            if batch.since == nil {
                #expect(Task.currentPriority == .background)
                queue?.enqueue("capture")
                #expect(Task.currentPriority == .userInitiated)
                #expect(queue?.takeCaptureBetweenRequests() == nil)
            }
            return .finished
        })
        #expect(await queue.raise(since: .now))
        Task(priority: .background) { _ = report.yield(await queue.doWaitingFrames { false }) }
        for await result in results { #expect(result); break }
        await queue.drain()
        queue.lower()
    }

    /// The raised frames go before the others that wait: a batch of those stops for them.
    @Test(.timeLimit(.minutes(1))) func raisedFramesComeBeforeTheOthersThatWait() async {
        let done = Mutex<[String]>([])
        let counts = Mutex((raised: 2, other: 3))
        let raise = Mutex<Task<Bool, Never>?>(nil)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { _ in }, waiting: { _, batch, shouldStop in
            let left = counts.withLock { counts -> Int in
                if batch.since == nil { counts.other -= 1 } else { counts.raised -= 1 }
                return batch.since == nil ? counts.other : counts.raised
            }
            guard left >= 0 else { return .finished }
            done.withLock { $0.append(batch.since == nil ? "waiting" : "raised") }
            // The raise begins while the first of the others is done.
            if batch.since == nil, left == 2 {
                raise.withLock { $0 = Task { await queue.raise(since: .now) } }
                while !shouldStop() { await Task.yield() }
            }
            return .continuing
        })
        #expect(await queue.doWaitingFrames(shouldDefer: { false }))
        #expect(await raise.withLock { $0 }?.value == true)
        #expect(done.withLock { $0 } == ["waiting", "raised", "raised", "waiting", "waiting"])
    }

    /// A raise that ends before its frames are done says so, and the frames stay waiting.
    @Test(.timeLimit(.minutes(1))) func aRaiseEndsWhenLowered() async {
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { _ in }, waiting: { _, _, shouldStop in
            start.yield()
            while !shouldStop() { await Task.yield() }
            return .continuing
        })
        let raise = Task { await queue.raise(since: .now) }
        for await _ in starts { break }
        queue.lower()
        #expect(await raise.value == false)
        await queue.drain()
    }

    /// The frames of a sealed chunk are done before the others that wait, at background
    /// priority; once they have waited too long, they and the frames just captured are done at
    /// utility priority, and the others at background priority again after them.
    @Test(.timeLimit(.minutes(1))) func framesOfASealedChunkThatWaitTooLongAreDoneAtUtilityPriority() async throws {
        let clock = TestClock()
        let chunk = Date(timeIntervalSinceReferenceDate: 1000)
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let done = Mutex<[String]>([])
        let counts = Mutex((sealed: 2, other: 2))
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: clock)
        queue.start(captured: { name in
            done.withLock { $0.append("\(name) at \(Self.name(of: Task.currentPriority))") }
        }, waiting: { _, batch, shouldStop in
            let isSealed = batch.since == chunk
            let left = counts.withLock { counts -> Int in
                if isSealed { counts.sealed -= 1 } else { counts.other -= 1 }
                return isSealed ? counts.sealed : counts.other
            }
            guard left >= 0 else {
                if !isSealed { end.yield() }
                return .finished
            }
            // The first of the others is in work until the chunk is sealed, and the first of the
            // chunk's until it is raised.
            if left == 1 {
                start.yield()
                while isSealed ? Task.currentPriority == .background : !shouldStop() { try? await Task.sleep(for: .milliseconds(1)) }
            }
            done.withLock { $0.append("\(isSealed ? "sealed" : "other") at \(Self.name(of: Task.currentPriority))") }
            return .continuing
        })
        Task(priority: .background) { await queue.doWaitingFrames(shouldDefer: { false }) }
        var started = starts.makeAsyncIterator()
        _ = await started.next()
        queue.beginWaitingFrames(since: chunk)
        _ = await started.next()
        let wait = Task { try await clock.sleep(for: FrameWorkQueue<String>.patience) }
        await clock.advance(by: FrameWorkQueue<String>.patience)
        try await wait.value
        queue.enqueue("captured")
        for await _ in ends { break }
        #expect(done.withLock { $0 } == [
            "other at background", "sealed at utility", "captured at utility", "sealed at utility", "other at background",
        ])
    }

    /// What a request for the frames of a sealed chunk leaves when it fails is taken over by
    /// the next, with the time those frames have waited.
    @Test(.timeLimit(.minutes(1))) func framesOfASealedChunkThatFailAreTriedWithTheNext() async throws {
        let clock = TestClock()
        let chunk = Date(timeIntervalSinceReferenceDate: 1000)
        let tries = Mutex<[String]>([])
        let (tried, didTry) = AsyncStream.makeStream(of: Void.self)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: clock)
        queue.start(captured: { _ in }, waiting: { _, batch, _ in
            #expect(batch.since == chunk)
            let count = tries.withLock { $0.append(Self.name(of: Task.currentPriority)); return $0.count }
            defer { didTry.yield() }
            return count == 1 ? .failed : .finished
        })
        var next = tried.makeAsyncIterator()
        queue.beginWaitingFrames(since: chunk)
        _ = await next.next()
        await queue.drain()
        let wait = Task { try await clock.sleep(for: FrameWorkQueue<String>.patience) }
        await clock.advance(by: FrameWorkQueue<String>.patience)
        try await wait.value
        queue.beginWaitingFrames(since: chunk + 300)
        _ = await next.next()
        #expect(tries.withLock { $0 } == ["background", "utility"])
    }

    @Test(.timeLimit(.minutes(1))) func workStopsWhenTheSystemAsks() async {
        let work = Work(waitingCount: 150)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { _ in }, waiting: { limit, _, shouldStop in work.doBatch(limit: limit, shouldStop: shouldStop) })
        #expect(await queue.doWaitingFrames(shouldDefer: { work.done.withLock { $0.count } >= 70 }) == false)
        #expect(work.done.withLock { $0.count } == 70)
    }

    @Test(.timeLimit(.minutes(1))) func workStopsWhenItFails() async {
        let calls = Mutex(0)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { _ in }, waiting: { _, _, _ in
            calls.withLock { $0 += 1 }
            return .failed
        })
        #expect(await queue.doWaitingFrames(shouldDefer: { false }) == false)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test(.timeLimit(.minutes(1))) func waitingWorkCanBeGivenUp() async {
        let work = Work(waitingCount: 150)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { _ in }, waiting: { limit, _, shouldStop in
            work.doBatch(limit: limit, shouldStop: shouldStop) {
                if work.done.withLock({ $0.count }) == 10 { queue.giveUp() }
            }
        })
        #expect(await queue.doWaitingFrames(shouldDefer: { false }) == false)
        #expect(work.done.withLock { $0.count } == 10)
    }

    /// Giving up cancels the frame in work, and the queue goes on with frames enqueued later.
    @Test(.timeLimit(.minutes(1))) func theFrameInWorkIsCancelledWhenGivenUp() async {
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let done = Mutex<[String]>([])
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        queue.start(captured: { [weak queue] name in
            if name == "first" {
                start.yield()
                do { try await Task.sleep(for: .seconds(3600)) } catch {
                    queue?.modelFailed()
                    done.withLock { $0.append("\(name) cancelled") }
                    return
                }
            }
            done.withLock { $0.append(name) }
        }, waiting: { _, _, _ in .finished })
        queue.enqueue("first")
        for await _ in starts { break }
        queue.giveUp()
        await queue.drain()
        queue.modelFailed()
        queue.enqueue("next")
        await queue.drain()
        #expect(done.withLock { $0 } == ["first cancelled", "next"])
    }

    /// Draining awaits the frame in work by its task, which raises it: the frame is told of
    /// the raise while the drain waits.
    @Test(.timeLimit(.minutes(1))) func drainingFramesRaisesTheFrameInWork() async {
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3, clock: TestClock())
        let (raised, raise) = AsyncStream.makeStream(of: Void.self)
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let priority = Mutex<TaskPriority?>(nil)
        queue.start(
            captured: { _ in
                await withTaskPriorityEscalationHandler {
                    start.yield()
                    for await _ in gate { break }
                } onPriorityEscalated: { _, _ in
                    raise.yield()
                }
                priority.withLock { $0 = Task.currentPriority }
            },
            waiting: { _, _, _ in .finished }
        )
        queue.enqueue("frame")
        // A raise before the work's handler is in place would not be heard.
        for await _ in started { break }
        let drain = Task(priority: .userInitiated) { await queue.drain() }
        for await _ in raised { break }
        open.yield()
        await drain.value
        #expect(priority.withLock { $0 }.map { $0 >= .userInitiated } == true)
    }
}
