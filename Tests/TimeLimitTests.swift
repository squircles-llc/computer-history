import Testing
@testable import App

struct TimeLimitTests {
    @Test func workThatFinishesGivesItsResultAndWorkThatDoesNotIsGivenUpOn() async throws {
        #expect(try await TimeLimit.run(.seconds(60)) { 7 } == 7)
        struct Broken: Error {}
        await #expect(throws: Broken.self) { try await TimeLimit.run(.seconds(60)) { throw Broken() } }
        await #expect(throws: TimeLimit.Exceeded.self) {
            try await TimeLimit.run(.milliseconds(20)) { try await Task.sleep(for: .seconds(3600)) }
        }
    }
}
