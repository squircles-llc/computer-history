import Synchronization
import Testing
@testable import App

struct TimeLimitTests {
    /// Measured on a clock that moves only when the test moves it, so that no limit is
    /// reached, or missed, because the Mac is busy.
    @Test(.timeLimit(.minutes(1))) func workThatFinishesGivesItsResultAndWorkThatDoesNotIsGivenUpOn() async throws {
        let clock = TestClock()
        #expect(try await TimeLimit.run(.seconds(10), on: clock) { 7 } == 7)
        struct Broken: Error {}
        await #expect(throws: Broken.self) { try await TimeLimit.run(.seconds(10), on: clock) { throw Broken() } }
        // Work given up on is cancelled.
        let (cancellations, cancellation) = AsyncStream.makeStream(of: Void.self)
        let waiting = Task {
            try await TimeLimit.run(.seconds(10), on: clock) {
                do { try await Task.sleep(for: .seconds(3600)) } catch { cancellation.yield() }
            }
        }
        await clock.advance(by: .seconds(10))
        await #expect(throws: TimeLimit.Exceeded.self) { try await waiting.value }
        var isCancelled = false
        for await _ in cancellations {
            isCancelled = true
            break
        }
        #expect(isCancelled)
    }

    /// The task that waits, cancelled, stops waiting at once and cancels the work, whether
    /// or not the work heeds it.
    @Test(.timeLimit(.minutes(1))) func cancellingTheWaitStopsItAndTheWork() async throws {
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let (cancellations, cancellation) = AsyncStream.makeStream(of: Void.self)
        let waiting = Task {
            try await TimeLimit.run(.seconds(3600), on: TestClock()) {
                start.yield()
                do { try await Task.sleep(for: .seconds(3600)) } catch { cancellation.yield() }
            }
        }
        for await _ in starts { break }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        for await _ in cancellations { break }
        // Work that does not heed it does not hold up the wait. Once that is seen, the work is
        // told to end by other means, so that it does not go on after the test.
        let finished = Flag()
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let deaf = Task {
            try await TimeLimit.run(.seconds(3600), on: TestClock()) {
                while !finished.isSet { await Task.yield() }
                end.yield()
            }
        }
        deaf.cancel()
        await #expect(throws: CancellationError.self) { try await deaf.value }
        finished.set()
        for await _ in ends { break }
    }

    /// A flag that work ignoring cancellation still reads.
    private final class Flag: Sendable {
        private let value = Atomic(false)
        var isSet: Bool { value.load(ordering: .relaxed) }
        func set() { value.store(true, ordering: .relaxed) }
    }

    /// The work is the waiting task's own: when that task is raised, because work of a higher priority waits for it, the work is raised with it.
    @Test(.timeLimit(.minutes(1))) func theWorkFollowsThePriorityOfTheTaskThatWaits() async throws {
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let waiting = Task(priority: .background) {
            try await TimeLimit.run(.seconds(3600), on: TestClock()) {
                let before = Task.currentPriority
                start.yield()
                while Task.currentPriority == before { try await Task.sleep(for: .milliseconds(1)) }
                return [before, Task.currentPriority]
            }
        }
        for await _ in starts { break }
        // The test's own task has a higher priority still, so it does not wait for a task: it waits for the answer.
        let (answers, answer) = AsyncStream.makeStream(of: [TaskPriority].self)
        Task(priority: .utility) { answer.yield((try? await waiting.value) ?? []) }
        var priorities: [TaskPriority] = []
        for await given in answers {
            priorities = given
            break
        }
        #expect(priorities == [.background, .utility])
    }

    /// The work also runs at a priority the waiting task was raised to before it began to wait:
    /// work of background priority, awaited from utility priority, is done at utility priority.
    @Test(.timeLimit(.minutes(1))) func theWorkTakesARaiseFromBeforeTheWait() async throws {
        let waiting = Task(priority: .background) {
            while Task.currentPriority == .background { try await Task.sleep(for: .milliseconds(1)) }
            return try await TimeLimit.run(.seconds(3600), on: TestClock()) { Task.currentPriority }
        }
        let (answers, answer) = AsyncStream.makeStream(of: TaskPriority?.self)
        Task(priority: .utility) { answer.yield(try? await waiting.value) }
        var priority: TaskPriority?
        for await given in answers {
            priority = given
            break
        }
        #expect(priority == .utility)
    }

    /// Work nobody waits for has the longer limit, and the shorter one from the moment it is
    /// raised for someone who waits.
    @Test(.timeLimit(.minutes(1))) func aRaiseShortensTheLimit() async throws {
        let clock = TestClock()
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let (raises, raise) = AsyncStream.makeStream(of: Void.self)
        let waiting = Task(priority: .background) {
            try await TimeLimit.run(.seconds(120), whenAwaited: .seconds(10), on: clock) {
                start.yield()
                while Task.currentPriority < .userInitiated { try await Task.sleep(for: .milliseconds(1)) }
                raise.yield()
                try await Task.sleep(for: .seconds(3600))
            }
        }
        for await _ in starts { break }
        waiting.escalatePriority(to: .userInitiated)
        for await _ in raises { break }
        await clock.advance(by: .seconds(10))
        await #expect(throws: TimeLimit.Exceeded.self) { try await waiting.value }
    }
}
