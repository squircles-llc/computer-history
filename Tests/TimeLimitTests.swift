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
}
