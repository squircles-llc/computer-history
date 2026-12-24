import Synchronization

/// Decides which of several batches goes on: one that goes first by its kind, whichever began
/// earlier, and among those of a kind the one that began first, each until it has ended.
///
/// A batch asks for its turn before each piece of its work (`turn(of:)`). A small batch of new
/// text therefore runs alone from the next piece on, whether it comes before or while a large
/// one of older text is made, and the two do not take turns, which would load a function of
/// the model for almost every piece.
nonisolated final class BatchTurns: Sendable {
    private struct State {
        var count = 0
        /// The batches begun and not ended, in the order they go.
        var batches: [(identifier: Int, goesFirst: Bool)] = []
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    /// Begins a batch. Each needs an `end(_:)`.
    /// - Parameter goesFirst: Whether it goes before the batches begun without this.
    func begin(goesFirst: Bool) -> Int {
        state.withLock { state in
            state.count += 1
            let place = goesFirst ? state.batches.firstIndex { !$0.goesFirst } : nil
            state.batches.insert((state.count, goesFirst), at: place ?? state.batches.endIndex)
            return state.count
        }
    }

    /// Returns once no batch goes before this one.
    func turn(of batch: Int) async {
        while state.withLock({ $0.batches.first?.identifier != batch }) {
            await withCheckedContinuation { continuation in
                let isItsTurn = state.withLock { state in
                    guard state.batches.first?.identifier != batch else { return true }
                    state.waiting.append(continuation)
                    return false
                }
                if isItsTurn { continuation.resume() }
            }
        }
    }

    func end(_ batch: Int) {
        let waiting = state.withLock { state in
            state.batches.removeAll { $0.identifier == batch }
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}
