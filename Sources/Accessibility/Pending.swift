import Synchronization

/// A value that was asked for and is taken later, by one taker.
///
/// What is asked is asked when the `Pending` is made, by the code that makes it and before
/// its maker goes on; the value is taken when its turn has come. So a question about an
/// event is put when the event is received, and its answer is joined to the event in the
/// order of the events.
nonisolated final class Pending<Value: Sendable>: Sendable {
    private enum State {
        case asked
        case awaited(@Sendable (Value) -> Void)
        case given(Value)
    }

    private let state = Mutex(State.asked)

    /// - Parameter ask: Asks, before it returns. It is given what takes the value, to be
    ///   called on any thread, then or later.
    init(_ ask: (@escaping @Sendable (Value) -> Void) -> Void) {
        ask { self.give($0) }
    }

    /// Gives the value. The first value given is the value; one given after it is left
    /// out. So whoever no longer needs the answer can give a value in its place, and the
    /// taker stops waiting.
    func give(_ value: Value) {
        let taker = state.withLock { state -> (@Sendable (Value) -> Void)? in
            switch state {
            case .given: return nil
            case .asked:
                state = .given(value)
                return nil
            case .awaited(let taker):
                state = .given(value)
                return taker
            }
        }
        taker?(value)
    }

    /// Whether the value was given.
    var isGiven: Bool {
        state.withLock { state in
            if case .given = state { return true }
            return false
        }
    }

    /// A value that is known.
    convenience init(_ value: Value) {
        self.init { $0(value) }
    }

    /// Has `taker` called with the value, now or when it is given.
    private func take(_ taker: @escaping @Sendable (Value) -> Void) {
        let given = state.withLock { state -> Value? in
            if case .given(let value) = state { return value }
            state = .awaited(taker)
            return nil
        }
        if let given { taker(given) }
    }

    var value: Value {
        get async {
            await withCheckedContinuation { waiter in take { waiter.resume(returning: $0) } }
        }
    }

    /// What `transform` makes of the value, in place of the value.
    func map<Other: Sendable>(_ transform: @escaping @Sendable (Value) -> Other) -> Pending<Other> {
        Pending<Other> { give in take { give(transform($0)) } }
    }
}
