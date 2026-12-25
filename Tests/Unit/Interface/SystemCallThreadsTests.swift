import Foundation
import Synchronization
import Testing
@testable import App

@Suite struct SystemCallThreadsTests {
    /// A call that never returns holds up its caller for the patience, once: the same app is
    /// not asked again until the call returns, and other apps are asked meanwhile.
    @Test(.timeLimit(.minutes(1))) func aCallThatNeverReturnsIsGivenUpOnce() async throws {
        let calls = SystemCallThreads(label: "Test", width: 1, patience: .milliseconds(200))
        let release = DispatchSemaphore(value: 0)
        let asked = Mutex(0)
        defer { release.signal() }
        let hanging: @Sendable () -> Int = {
            asked.withLock { $0 += 1 }
            release.wait()
            release.signal()
            return 1
        }
        #expect(await calls.run("a", group: "a", hanging) == nil)
        #expect(await calls.run("a", group: "a", hanging) == nil)
        #expect(calls.runWaiting("a icon", group: "a", hanging) == nil)
        #expect(asked.withLock { $0 } == 1)
        // The place the hanging call held is given back when it is given up.
        #expect(await calls.run("b", group: "b") { 2 } == 2)
        #expect(calls.runWaiting("c", group: "c") { 3 } == 3)
        let start = ContinuousClock.now
        #expect(calls.runWaiting("d", group: "d", { release.wait(); release.signal(); return 4 }) == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    /// A call that returns after the patience hands its answer on, and its app is asked again.
    @Test(.timeLimit(.minutes(1))) @MainActor func aLateAnswerIsHandedOn() async throws {
        let calls = SystemCallThreads(label: "Test", width: 2, patience: .milliseconds(100))
        let release = DispatchSemaphore(value: 0)
        let (answers, continuation) = AsyncStream<Int>.makeStream()
        #expect(await calls.run("a", group: "a", late: { continuation.yield($0) }) { release.wait(); return 7 } == nil)
        release.signal()
        var iterator = answers.makeAsyncIterator()
        #expect(await iterator.next() == 7)
        #expect(await calls.run("a", group: "a") { 8 } == 8)
    }
}
