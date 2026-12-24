import Synchronization
import Testing
@testable import App

/// The answer to a question that is taken later: one state for a question, and an answer
/// judged at the moment it arrives.
@Suite(.timeLimit(.minutes(1))) struct PendingTests {
    /// The arrival of the answer to a question that a test asks.
    private final class Arrival<Answer: Sendable>: Sendable {
        private let give = Mutex<(@Sendable (Asked<Answer>) -> Void)?>(nil)

        func pending(refusing isLate: (@Sendable () -> Bool)? = nil) -> Pending<Answer> {
            Pending(refusing: isLate) { give in self.give.withLock { $0 = give } }
        }

        func callAsFunction(_ value: Asked<Answer>) { give.withLock { $0 }?(value) }
    }

    /// An answer that has arrived is the answer: giving the wait up after it changes
    /// nothing. Without an answer, giving up ends the wait, and an answer after it is none.
    @Test func theFirstOfAnswerAndGivingUpCounts() async {
        let first = Arrival<Int>()
        let answered = first.pending()
        #expect(!answered.isGiven)
        first(.answered(1))
        #expect(answered.isGiven)
        answered.giveUp()
        #expect(await answered.value == .answered(1))
        let second = Arrival<Int>()
        let givenUp = second.pending()
        givenUp.giveUp()
        second(.answered(1))
        #expect(await givenUp.value == .unanswered)
    }

    /// An answer is judged by the moment it arrives at, and by nothing after: one that
    /// arrived in time stays when it is late afterwards and is taken then, and one that
    /// arrives late is none.
    @Test func anAnswerIsJudgedByTheMomentItArrives() async {
        let isLate = Mutex(false)
        let (early, late) = (Arrival<Int>(), Arrival<Int>())
        let inTime = early.pending { isLate.withLock { $0 } }
        let tooLate = late.pending { isLate.withLock { $0 } }
        early(.answered(1))
        isLate.withLock { $0 = true }
        late(.answered(1))
        #expect(await inTime.value == .answered(1))
        #expect(await tooLate.value == .unanswered)
        #expect(!inTime.wasLate && tooLate.wasLate)
    }

    /// Why there is no answer can be told: the time was over, or what came in time says
    /// that nothing is known. A wait given up before its time was not late.
    @Test func noAnswerTellsWhetherItsTimeWasOver() {
        let isLate = Mutex(false)
        let (unknown, silent, dropped) = (Arrival<Int>(), Arrival<Int>(), Arrival<Int>())
        let toldNothing = unknown.pending { isLate.withLock { $0 } }
        let neverCame = silent.pending { isLate.withLock { $0 } }
        let givenUp = dropped.pending { isLate.withLock { $0 } }
        #expect(!neverCame.wasLate)
        unknown(.unanswered)
        givenUp.giveUp()
        isLate.withLock { $0 = true }
        neverCame.giveUp()
        #expect(!toldNothing.wasLate && !givenUp.wasLate && neverCame.wasLate)
    }

    /// Whoever waits for the answer is released at once by the first of the two: by the
    /// answer, and by the giving up of a wait whose answer never arrives. There is no
    /// moment at which giving up does not release.
    @Test func theTakerIsReleasedByTheAnswerAndByGivingUp() async {
        let arrival = Arrival<Int>()
        let answered = arrival.pending()
        let silent = Arrival<Int>().pending()
        async let first = answered.value
        async let second = silent.value
        // Both takers wait before anything ends their wait, in the usual course.
        await Task.yield()
        arrival(.answered(3))
        silent.giveUp()
        #expect(await first == .answered(3))
        #expect(await second == .unanswered)
    }
}
