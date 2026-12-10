import Synchronization
import Testing
@testable import App

/// The order in which frames are worked on: frames just captured first, and the frames that
/// wait in the library in between, until none is left.
struct FrameWorkQueueTests {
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

    @Test(.timeLimit(.minutes(1))) func waitingFramesAreDoneUntilNoneIsLeft() async {
        let work = Work(waitingCount: 150)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        queue.start(captured: { _ in }, waiting: { limit, shouldStop in work.doBatch(limit: limit, shouldStop: shouldStop) })
        #expect(await queue.doWaitingFrames(shouldDefer: { false }))
        #expect(work.waitingCount.withLock { $0 } == 0)
        #expect(work.done.withLock { $0.count } == 150)
    }

    @Test(.timeLimit(.minutes(1))) func framesJustCapturedComeFirst() async {
        let work = Work(waitingCount: 5)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        let isCaptureDone = Mutex(false)
        queue.start(
            captured: { name in work.done.withLock { $0.append(name) } },
            waiting: { limit, shouldStop in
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

    /// Frames that wait are catch-up, which gives way to everything else; frames just captured are live work.
    @Test(.timeLimit(.minutes(1))) func waitingFramesAreDoneAtBackgroundPriority() async {
        let priorities = Mutex<[String: TaskPriority]>([:])
        let isWaitingDone = Mutex(false)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        queue.start(
            captured: { _ in priorities.withLock { $0["captured"] = Task.currentPriority } },
            waiting: { _, _ in
                guard !isWaitingDone.withLock({ $0 }) else { return .finished }
                isWaitingDone.withLock { $0 = true }
                priorities.withLock { $0["waiting"] = Task.currentPriority }
                return .continuing
            }
        )
        queue.enqueue("captured")
        await queue.drain()
        #expect(await queue.doWaitingFrames(shouldDefer: { false }))
        #expect(priorities.withLock { $0 } == ["captured": .utility, "waiting": .background])
    }

    /// A frame just captured waits only for the one waiting frame in work, which is raised to its priority meanwhile.
    @Test(.timeLimit(.minutes(1))) func aCapturedFrameRaisesTheWaitingFrameInWork() async {
        let done = Mutex<[String]>([])
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        queue.start(
            captured: { name in done.withLock { $0.append(name) } },
            waiting: { _, shouldStop in
                guard done.withLock({ $0.isEmpty }) else { return .finished }
                let before = Task.currentPriority
                queue.enqueue("captured")
                // The frame in work goes on until it is raised; the test's time limit ends it if it never is.
                while Task.currentPriority == before { try? await Task.sleep(for: .milliseconds(1)) }
                done.withLock { $0.append("waiting from \(before == .background ? "background" : "another") to \(Task.currentPriority == .utility ? "utility" : "another"), asked to stop: \(shouldStop())") }
                return .continuing
            }
        )
        #expect(await queue.doWaitingFrames(shouldDefer: { false }))
        #expect(done.withLock { $0 } == ["waiting from background to utility, asked to stop: true", "captured"])
    }

    @Test(.timeLimit(.minutes(1))) func workStopsWhenTheSystemAsks() async {
        let work = Work(waitingCount: 150)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        queue.start(captured: { _ in }, waiting: { limit, shouldStop in work.doBatch(limit: limit, shouldStop: shouldStop) })
        #expect(await queue.doWaitingFrames(shouldDefer: { work.done.withLock { $0.count } >= 70 }) == false)
        #expect(work.done.withLock { $0.count } == 70)
    }

    @Test(.timeLimit(.minutes(1))) func workStopsWhenItFails() async {
        let calls = Mutex(0)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        queue.start(captured: { _ in }, waiting: { _, _ in
            calls.withLock { $0 += 1 }
            return .failed
        })
        #expect(await queue.doWaitingFrames(shouldDefer: { false }) == false)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test(.timeLimit(.minutes(1))) func waitingWorkCanBeGivenUp() async {
        let work = Work(waitingCount: 150)
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        queue.start(captured: { _ in }, waiting: { limit, shouldStop in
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
        let queue = FrameWorkQueue<String>(maximumCapturedCount: 3)
        queue.start(captured: { name in
            start.yield()
            do { try await Task.sleep(for: .seconds(3600)) } catch { done.withLock { $0.append("\(name) cancelled") }; return }
            done.withLock { $0.append(name) }
        }, waiting: { _, _ in .finished })
        queue.enqueue("first")
        for await _ in starts { break }
        queue.giveUp()
        await queue.drain()
        #expect(done.withLock { $0 } == ["first cancelled"])
    }
}
