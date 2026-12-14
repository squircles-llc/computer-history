import Synchronization
import Testing
@testable import App

/// The answer to a question that is taken later: one state for a question, and an answer
/// judged at the moment it arrives.
@Suite(.timeLimit(.minutes(1))) struct PendingTests {
    /// The arrival of the answer to a question that a test asks.
    private final class Arrival<Answer: Sendable>: Sendable {
        private let arrive = Mutex<(@Sendable (@Sendable () -> Asked<Answer>) -> Void)?>(nil)

        func pending(refusing isLate: (@Sendable () -> Bool)? = nil) -> Pending<Answer> {
            Pending(refusing: isLate) { arrived in arrive.withLock { $0 = arrived } }
        }

        func callAsFunction(_ make: @escaping @Sendable () -> Asked<Answer>) { arrive.withLock { $0 }?(make) }
    }

    /// An answer that has arrived is the answer: giving the wait up after it changes
    /// nothing. Without an answer, giving up ends the wait, and an answer after it is none.
    @Test func theFirstOfAnswerAndGivingUpCounts() async {
        let first = Arrival<Int>()
        let answered = first.pending()
        #expect(!answered.isGiven)
        first { .answered(1) }
        answered.giveUp()
        #expect(answered.isGiven)
        #expect(await answered.value == .answered(1))
        let second = Arrival<Int>()
        let givenUp = second.pending()
        givenUp.giveUp()
        second { .answered(1) }
        #expect(await givenUp.value == .unanswered)
    }

    /// Nothing comes between the arrival of an answer and what its taker is given: here
    /// the wait is given up in the very step that makes the answer of what arrived. The
    /// answer arrived first and stays.
    @Test func nothingComesBetweenAnArrivalAndItsAnswer() async {
        let arrival = Arrival<Int>()
        let pending = arrival.pending()
        arrival {
            pending.giveUp()
            return .answered(2)
        }
        #expect(await pending.value == .answered(2))
    }

    /// An answer is judged by the moment it arrives at, and by nothing after: one that
    /// arrived in time stays when it is late afterwards and is taken then, and one that
    /// arrives late is none, and nothing is made of it.
    @Test func anAnswerIsJudgedByTheMomentItArrives() async {
        let isLate = Mutex(false)
        let (early, late) = (Arrival<Int>(), Arrival<Int>())
        let inTime = early.pending { isLate.withLock { $0 } }
        let tooLate = late.pending { isLate.withLock { $0 } }
        early { .answered(1) }
        isLate.withLock { $0 = true }
        let made = Mutex(false)
        late {
            made.withLock { $0 = true }
            return .answered(1)
        }
        #expect(await inTime.value == .answered(1))
        #expect(await tooLate.value == .unanswered)
        #expect(made.withLock { $0 } == false)
    }

    /// What is made of an answer is made when it arrives, once, and not when it is taken.
    @Test func theAnswerIsMadeWhenItArrives() async {
        let arrival = Arrival<Int>()
        let pending = arrival.pending()
        let count = Mutex(0)
        arrival {
            count.withLock { $0 += 1 }
            return .answered(1)
        }
        #expect(count.withLock { $0 } == 1 && pending.isGiven)
        #expect(await pending.value == .answered(1))
        #expect(count.withLock { $0 } == 1)
    }
}
