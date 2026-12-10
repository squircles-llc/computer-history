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
}
