import Dispatch
import Testing

/// How long a test waits, in real time, for work that another thread, task or process
/// does. This is no check of how long the work takes: it is the limit that ends a wait
/// for what never comes, so that a fault fails one test and does not hold the whole run.
/// A time limit of a suite does not do that by itself: it cancels the test's task, and a
/// wait that does not look at the cancellation goes on.
enum TestWait {
    static let limit: Duration = .seconds(60)

    /// How long a test case may take at most before the process of the tests is stopped.
    /// It is more than any time limit of a suite and the limit of a wait together.
    static let last: DispatchTimeInterval = .seconds(180)

    struct NothingCame: Error, CustomStringConvertible {
        let description: String
    }
}

/// Waits until `condition` holds, for work that is done elsewhere. When it does not hold
/// within `TestWait.limit`, the wait throws an error that names `work`, which fails the
/// test where the wait was made; it throws too when the test is cancelled.
/// - Parameter work: What is waited for, as a clause: "the process has the question".
func wait(until work: String, isolation: isolated (any Actor)? = #isolation, _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + TestWait.limit
    while await !condition() {
        guard ContinuousClock.now < deadline else {
            throw TestWait.NothingCame(description: "Waited \(TestWait.limit) until \(work), and that did not come.")
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// Stops the process of the tests when a test case has not ended `TestWait.last` after it
/// began: something in it waits for what never comes, in a way that neither the limit of
/// a wait nor the time limit of the suite ends (a thread that is blocked, an answer that
/// is never given). The run then fails with the name of the test, and does not stand
/// still, with everything that waits for it, until somebody looks.
struct EndsInTime: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    @concurrent func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        let name = test.name
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + TestWait.last)
        timer.setEventHandler {
            fatalError("The test \(name) did not end within \(TestWait.last) of real time: something in it waits for what never comes. The process of the tests is stopped so that the run ends.")
        }
        timer.resume()
        defer { timer.cancel() }
        try await function()
    }
}

extension Trait where Self == EndsInTime {
    /// The process of the tests is stopped when a test case of the suite does not end.
    static var endsInTime: Self { Self() }
}
