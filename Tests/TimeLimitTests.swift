import Testing
@testable import App

struct TimeLimitTests {
    @Test func workThatFinishesGivesItsResultAndWorkThatDoesNotIsGivenUpOn() async throws {
        #expect(try await TimeLimit.run(.seconds(60)) { 7 } == 7)
        struct Broken: Error {}
        await #expect(throws: Broken.self) { try await TimeLimit.run(.seconds(60)) { throw Broken() } }
        // Work given up on is cancelled.
        let (cancellations, cancellation) = AsyncStream.makeStream(of: Void.self)
        await #expect(throws: TimeLimit.Exceeded.self) {
            try await TimeLimit.run(.milliseconds(20)) {
                do { try await Task.sleep(for: .seconds(3600)) } catch { cancellation.yield() }
            }
        }
        let isCancelled = try await TimeLimit.run(.seconds(10)) {
            for await _ in cancellations { return true }
            return false
        }
        #expect(isCancelled)
    }

    /// The task that waits, cancelled, stops waiting at once and cancels the work, whether
    /// or not the work heeds it.
    @Test(.timeLimit(.minutes(1))) func cancellingTheWaitStopsItAndTheWork() async throws {
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let (cancellations, cancellation) = AsyncStream.makeStream(of: Void.self)
        let waiting = Task {
            try await TimeLimit.run(.seconds(3600)) {
                start.yield()
                do { try await Task.sleep(for: .seconds(3600)) } catch { cancellation.yield() }
            }
        }
        for await _ in starts { break }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        for await _ in cancellations { break }
        // Work that does not heed it does not hold up the wait.
        let deaf = Task { try await TimeLimit.run(.seconds(3600)) { while true { await Task.yield() } } }
        deaf.cancel()
        await #expect(throws: CancellationError.self) { try await deaf.value }
    }
}
