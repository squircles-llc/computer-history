import Synchronization

/// The answer to a question that was asked and is taken later, by one taker.
///
/// What is asked is asked when the `Pending` is made, by the code that makes it and before
/// its maker goes on; the answer is taken when its turn has come. So a question about an
/// event is put when the event is received, and its answer is joined to the event in the
/// order of the events.
///
/// A question has one state, and the answer arrives complete: nothing is made of it
/// after. It is judged at the moment it arrives, under one lock, by what the question
/// was given before it was asked: neither what runs later nor when the answer is taken
/// changes whether it counts. The first of the arrival of an answer and the giving up of
/// the wait is what counts, and either of them releases the taker at once.
nonisolated final class Pending<Answer: Sendable>: Sendable {
    private enum State {
        case asked((@Sendable (Asked<Answer>) -> Void)?)
        case given(Asked<Answer>, wasLate: Bool)
    }

    private let state = Mutex(State.asked(nil))
    private let isLate: (@Sendable () -> Bool)?

    /// - Parameters:
    ///   - isLate: Tells whether an answer that arrives now arrives too late. It is asked
    ///     at the arrival, in the step that takes the answer; an answer that is late is
    ///     none. The question has it before it is asked, so no answer arrives unjudged.
    ///   - ask: Asks, before it returns. It is given what takes the answer, to be called
    ///     once, on any thread, then or later.
    init(refusing isLate: (@Sendable () -> Bool)? = nil, _ ask: (@escaping @Sendable (Asked<Answer>) -> Void) -> Void) {
        self.isLate = isLate
        ask { self.end(with: $0, isArrival: true) }
    }

    /// An answer that is known, or known not to come.
    convenience init(_ value: Asked<Answer>) {
        self.init { $0(value) }
    }

    /// Ends the wait: the question has no answer, unless one has arrived, which stays. So
    /// whoever no longer needs the answer has the taker stop waiting.
    func giveUp() {
        end(with: .unanswered, isArrival: false)
    }

    private func end(with value: Asked<Answer>, isArrival: Bool) {
        let ended = state.withLock { state -> (taker: (@Sendable (Asked<Answer>) -> Void)?, value: Asked<Answer>)? in
            guard case .asked(let taker) = state else { return nil }
            let wasLate = isLate?() == true
            let value = isArrival && wasLate ? .unanswered : value
            state = .given(value, wasLate: wasLate)
            return (taker, value)
        }
        if let ended { ended.taker?(ended.value) }
    }

    /// Whether the wait is over: an answer has arrived, or the wait was given up.
    var isGiven: Bool {
        state.withLock { state in
            if case .given = state { return true }
            return false
        }
    }

    /// Whether the wait ended after the time an answer had: that, and not what was
    /// answered, is then why there is no answer.
    var wasLate: Bool {
        state.withLock { state in
            if case .given(_, wasLate: true) = state { return true }
            return false
        }
    }

    var value: Asked<Answer> {
        get async {
            await withCheckedContinuation { waiter in
                let given = state.withLock { state -> Asked<Answer>? in
                    if case .given(let value, _) = state { return value }
                    state = .asked { waiter.resume(returning: $0) }
                    return nil
                }
                if let given { waiter.resume(returning: given) }
            }
        }
    }
}
