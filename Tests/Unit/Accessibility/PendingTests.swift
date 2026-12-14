import Synchronization
import Testing
@testable import App

/// The answer to a question that is taken later: one state for a question, whatever is
/// made of its answer.
@Suite(.timeLimit(.minutes(1))) struct PendingTests {
    /// What gives the answer of a question that a test asks.
    private final class Giver<Answer: Sendable>: Sendable {
        private let give = Mutex<(@Sendable (Asked<Answer>) -> Void)?>(nil)

        var pending: Pending<Answer> { Pending { taker in give.withLock { $0 = taker } } }

        func callAsFunction(_ value: Asked<Answer>) { give.withLock { $0 }?(value) }
    }

    /// An answer that has come is the answer: giving the wait up after it changes
    /// nothing, at the question or at what was made of its answer. Without an answer,
    /// giving up either one ends the wait of both.
    @Test func theFirstOfAnswerAndGivingUpCounts() async {
        let give = Giver<Int>()
        let asked = give.pending
        let made = asked.map { $0 + 1 }
        #expect(!asked.isGiven && !made.isGiven)
        give(.answered(1))
        made.giveUp()
        #expect(asked.isGiven && made.isGiven)
        #expect(await made.value == .answered(2))
        let other = Giver<Int>()
        let source = other.pending
        let mapped = source.map { $0 + 1 }
        mapped.giveUp()
        other(.answered(1))
        #expect(await source.value == .unanswered)
    }

    /// Nothing comes between the taking of an answer and what its taker is given: here
    /// the wait is given up, at what was made of the answer, in the very step that makes
    /// it. The answer came first and stays.
    @Test func nothingComesBetweenAnAnswerAndWhatIsMadeOfIt() async {
        let give = Giver<Int>()
        let made = Mutex<Pending<Int>?>(nil)
        let mapped = give.pending.map { value in
            made.withLock { $0 }?.giveUp()
            return value + 1
        }
        made.withLock { $0 = mapped }
        give(.answered(1))
        #expect(await mapped.value == .answered(2))
    }

    /// An answer that comes late is no answer, and one that came in time stays when it
    /// is late afterwards. That is read where the answer comes, also for what was made
    /// of the answer.
    @Test func anAnswerIsJudgedByTheTimeItComesAt() async {
        let isLate = Mutex(false)
        let (early, late) = (Giver<Int>(), Giver<Int>())
        let (inTime, tooLate) = (early.pending.map { $0 + 1 }, late.pending.map { $0 + 1 })
        inTime.refuse { isLate.withLock { $0 } }
        tooLate.refuse { isLate.withLock { $0 } }
        early(.answered(1))
        isLate.withLock { $0 = true }
        late(.answered(1))
        #expect(await inTime.value == .answered(2))
        #expect(await tooLate.value == .unanswered)
        // An answer that came before anything was said of its time counts only when it
        // is not late by then.
        let known = Pending<Int>(.answered(1))
        known.refuse { true }
        #expect(await known.value == .unanswered)
    }
}
