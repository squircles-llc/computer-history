import Foundation
import Synchronization
import Testing
@testable import App

@Suite struct SystemCallThreadsTests {
    /// Callers that ask the same question while it is answered share the one call and its answer.
    @Test(.timeLimit(.minutes(1))) func callersOfOneQuestionShareItsAnswer() async throws {
        let calls = SystemCallThreads(label: "Test", width: 4, patience: .seconds(5))
        let asked = Mutex(0)
        let work: @Sendable () -> Int = {
            asked.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.2)
            return 5
        }
        async let first = calls.run("a", group: "a", work)
        async let second = calls.run("a", group: "a", work)
        async let third = Task.detached { calls.runWaiting("a", group: "a", work) }.value
        let answers = await [first, second, third]
        #expect(answers == [5, 5, 5])
        #expect(asked.withLock { $0 } == 1)
    }

    /// An answer that comes before its caller waits for it is not lost, and its app is not
    /// taken for one that does not answer.
    @Test(.timeLimit(.minutes(1))) func anAnswerBeforeTheWaitIsNotLost() async {
        let calls = SystemCallThreads(label: "Test", width: 4, patience: .seconds(5))
        let start = ContinuousClock.now
        for round in 0..<500 {
            async let first = calls.run("a", group: "a") { round }
            async let second = Task.detached { calls.runWaiting("a", group: "a") { round } }.value
            let answers = await [first, second]
            #expect(answers == [round, round])
        }
        let missing: String?? = await calls.run("b", group: "b") { nil }
        #expect(missing == .some(nil))
        let missingWaiting: String?? = calls.runWaiting("b", group: "b") { nil }
        #expect(missingWaiting == .some(nil))
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    /// A call that never returns holds its callers up for the patience, once: while it is
    /// overdue its app is not asked again, and every caller that went on without it is handed
    /// the answer when it comes. Other apps are asked meanwhile.
    @Test(.timeLimit(.minutes(1))) @MainActor func aCallThatDoesNotReturnIsGivenUpOnceAndAnsweredLate() async throws {
        let calls = SystemCallThreads(label: "Test", width: 1, patience: .milliseconds(200))
        let release = DispatchSemaphore(value: 0)
        let asked = Mutex(0)
        let hanging: @Sendable () -> Int = {
            asked.withLock { $0 += 1 }
            release.wait()
            return 1
        }
        let (answers, continuation) = AsyncStream<Int>.makeStream()
        let late: @MainActor @Sendable (Int) -> Void = { continuation.yield($0) }
        #expect(await calls.run("a", group: "a", late: late, hanging) == nil)
        let start = ContinuousClock.now
        #expect(await calls.run("a", group: "a", late: late, hanging) == nil)
        #expect(calls.runWaiting("a icon", group: "a", hanging) == nil)
        #expect(ContinuousClock.now - start < .milliseconds(150))
        // The one place was given back when the call was given up.
        #expect(await calls.run("b", group: "b") { 2 } == 2)
        #expect(asked.withLock { $0 } == 1)

        release.signal()
        var iterator = answers.makeAsyncIterator()
        #expect(await iterator.next() == 1)
        #expect(await iterator.next() == 1)
        #expect(await calls.run("a", group: "a") { 3 } == 3)
    }
}
