import Synchronization

/// The answer to a question that was asked and is taken later, by one taker.
///
/// What is asked is asked when the `Pending` is made, by the code that makes it and before
/// its maker goes on; the answer is taken when its turn has come. So a question about an
/// event is put when the event is received, and its answer is joined to the event in the
/// order of the events.
///
/// A question has one state, whatever is made of its answer (`map`): whether an answer
/// came in time, and whether the wait was given up before it came, is decided once, under
/// one lock, where the answer comes. No second value follows the first one later, so
/// nothing can come between an answer that was taken and what its taker is given.
nonisolated final class Pending<Answer: Sendable>: Sendable {
    /// The state of one question, whose answer is a `Raw`.
    private final class Question<Raw: Sendable>: Sendable {
        private enum State {
            /// - Parameter isLate: Tells whether an answer that comes now comes too late.
            case asked(isLate: (@Sendable () -> Bool)?)
            case awaited(@Sendable (Asked<Raw>) -> Void, isLate: (@Sendable () -> Bool)?)
            case given(Asked<Raw>)
        }

        private let state = Mutex(State.asked(isLate: nil))

        /// The answer has come, or the wait is given up (`unanswered`). The first of them
        /// counts. An answer that comes too late is no answer: that is read and the
        /// answer is taken in one step.
        func give(_ value: Asked<Raw>) {
            let taken = state.withLock { state -> (taker: @Sendable (Asked<Raw>) -> Void, value: Asked<Raw>)? in
                let taker: (@Sendable (Asked<Raw>) -> Void)?
                let isLate: (@Sendable () -> Bool)?
                switch state {
                case .given: return nil
                case .asked(let limit): (taker, isLate) = (nil, limit)
                case .awaited(let waiting, let limit): (taker, isLate) = (waiting, limit)
                }
                let counted: Asked<Raw> = isLate?() == true ? .unanswered : value
                state = .given(counted)
                return taker.map { ($0, counted) }
            }
            if let taken { taken.taker(taken.value) }
        }

        func refuse(when isLate: @escaping @Sendable () -> Bool) {
            state.withLock { state in
                switch state {
                case .asked: state = .asked(isLate: isLate)
                case .awaited(let taker, _): state = .awaited(taker, isLate: isLate)
                // It came before this was said. When that is not known to have been in
                // time, it does not count.
                case .given: if isLate() { state = .given(.unanswered) }
                }
            }
        }

        var isGiven: Bool {
            state.withLock { state in
                if case .given = state { return true }
                return false
            }
        }

        func take(_ taker: @escaping @Sendable (Asked<Raw>) -> Void) {
            let given = state.withLock { state -> Asked<Raw>? in
                switch state {
                case .given(let value): return value
                case .asked(let isLate), .awaited(_, let isLate):
                    state = .awaited(taker, isLate: isLate)
                    return nil
                }
            }
            if let given { taker(given) }
        }
    }

    private let take: @Sendable (@escaping @Sendable (Asked<Answer>) -> Void) -> Void
    private let end: @Sendable () -> Void
    private let limit: @Sendable (@escaping @Sendable () -> Bool) -> Void
    private let given: @Sendable () -> Bool

    private init(
        take: @escaping @Sendable (@escaping @Sendable (Asked<Answer>) -> Void) -> Void, end: @escaping @Sendable () -> Void,
        limit: @escaping @Sendable (@escaping @Sendable () -> Bool) -> Void, given: @escaping @Sendable () -> Bool
    ) {
        (self.take, self.end, self.limit, self.given) = (take, end, limit, given)
    }

    /// - Parameter ask: Asks, before it returns. It is given what takes the answer, to be
    ///   called on any thread, then or later, with `unanswered` when there is none.
    convenience init(_ ask: (@escaping @Sendable (Asked<Answer>) -> Void) -> Void) {
        let question = Question<Answer>()
        self.init(take: question.take, end: { question.give(.unanswered) }, limit: question.refuse, given: { question.isGiven })
        ask(question.give)
    }

    /// An answer that is known, or known not to come.
    convenience init(_ value: Asked<Answer>) {
        self.init { $0(value) }
    }

    /// Ends the wait: the question has no answer, unless one has come, which stays. So
    /// whoever no longer needs the answer has the taker stop waiting.
    func giveUp() { end() }

    /// From now on an answer that comes when `isLate` says so is no answer. It is asked
    /// where the answer comes, in the same step that takes the answer.
    func refuse(when isLate: @escaping @Sendable () -> Bool) { limit(isLate) }

    /// Whether the answer has come, or the wait was given up.
    var isGiven: Bool { given() }

    var value: Asked<Answer> {
        get async {
            await withCheckedContinuation { waiter in take { waiter.resume(returning: $0) } }
        }
    }

    /// What `transform` makes of the answer, in place of the answer. It is the same
    /// question: giving up either one gives up both, and an answer that counts for one
    /// counts for the other.
    func map<Other: Sendable>(_ transform: @escaping @Sendable (Answer) -> Other) -> Pending<Other> {
        Pending<Other>(
            take: { [take] taker in
                take { asked in
                    switch asked {
                    case .answered(let answer): taker(.answered(transform(answer)))
                    case .unanswered: taker(.unanswered)
                    }
                }
            },
            end: end, limit: limit, given: given
        )
    }
}
