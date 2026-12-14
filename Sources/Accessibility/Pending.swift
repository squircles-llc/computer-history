import Synchronization

/// The answer to a question that was asked and is taken later, by one taker.
///
/// What is asked is asked when the `Pending` is made, by the code that makes it and before
/// its maker goes on; the answer is taken when its turn has come. So a question about an
/// event is put when the event is received, and its answer is joined to the event in the
/// order of the events.
///
/// A question has one state. Its answer is judged at the moment it arrives, under one
/// lock, by what the question was given before it was asked: neither what is done with
/// the answer later, nor when it is taken, changes whether it counts. The first of the
/// arrival of an answer and the giving up of the wait is what counts.
nonisolated final class Pending<Answer: Sendable>: Sendable {
    private enum State {
        case asked((@Sendable (Asked<Answer>) -> Void)?)
        /// An answer arrived in time and is being made into what the taker is given.
        /// The wait can no longer be given up.
        case arriving((@Sendable (Asked<Answer>) -> Void)?)
        case given(Asked<Answer>)
    }

    private let state = Mutex(State.asked(nil))
    private let isLate: (@Sendable () -> Bool)?

    /// - Parameters:
    ///   - isLate: Tells whether an answer that arrives now arrives too late. It is asked
    ///     at the arrival, in the step that takes the answer; an answer that is late is
    ///     none. The question has it before it is asked, so no answer arrives unjudged.
    ///   - ask: Asks, before it returns. It is given what takes the answer, to be called
    ///     once, on any thread, then or later. What it is called with makes the answer
    ///     of what arrived (`unanswered` when there is none): that runs at the arrival,
    ///     once, outside the lock, and only for an answer that counts.
    init(refusing isLate: (@Sendable () -> Bool)? = nil, _ ask: (@escaping @Sendable (@Sendable () -> Asked<Answer>) -> Void) -> Void) {
        self.isLate = isLate
        ask { self.arrive($0) }
    }

    /// An answer that is known, or known not to come.
    convenience init(_ value: Asked<Answer>) {
        self.init { $0 { value } }
    }

    private func arrive(_ make: @Sendable () -> Asked<Answer>) {
        let late = state.withLock { state -> (isLate: Bool, taker: (@Sendable (Asked<Answer>) -> Void)?)? in
            guard case .asked(let taker) = state else { return nil }
            guard isLate?() == true else {
                state = .arriving(taker)
                return (false, nil)
            }
            state = .given(.unanswered)
            return (true, taker)
        }
        guard let late else { return }
        guard !late.isLate else {
            late.taker?(.unanswered)
            return
        }
        let value = make()
        let taker = state.withLock { state -> (@Sendable (Asked<Answer>) -> Void)? in
            guard case .arriving(let taker) = state else { return nil }
            state = .given(value)
            return taker
        }
        taker?(value)
    }

    /// Ends the wait: the question has no answer, unless one has arrived, which stays. So
    /// whoever no longer needs the answer has the taker stop waiting.
    func giveUp() {
        let taker = state.withLock { state -> (@Sendable (Asked<Answer>) -> Void)? in
            guard case .asked(let taker) = state else { return nil }
            state = .given(.unanswered)
            return taker
        }
        taker?(.unanswered)
    }

    /// Whether the wait is over: an answer has arrived and was made, or the wait was given up.
    var isGiven: Bool {
        state.withLock { state in
            if case .given = state { return true }
            return false
        }
    }

    /// Has `taker` called with the answer, now or when it is there.
    private func take(_ taker: @escaping @Sendable (Asked<Answer>) -> Void) {
        let given = state.withLock { state -> Asked<Answer>? in
            switch state {
            case .given(let value): return value
            case .asked: state = .asked(taker)
            case .arriving: state = .arriving(taker)
            }
            return nil
        }
        if let given { taker(given) }
    }

    var value: Asked<Answer> {
        get async {
            await withCheckedContinuation { waiter in take { waiter.resume(returning: $0) } }
        }
    }
}
