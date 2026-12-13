import Synchronization

/// A system operation may outlive its caller's cancellation. The test holds
/// only the first call and can always release it, including from a defer.
final class TestSuspension: Sendable {
    struct ProducerFinished: Error {}
    private enum State {
        case waiting
        case suspended(CheckedContinuation<Void, Never>)
        case released
    }
    private let state = Mutex(State.waiting)
    private let arrival = AsyncStream.makeStream(of: Void.self)

    func suspendOnce() async {
        await withCheckedContinuation { continuation in
            let held = state.withLock { state in
                guard case .waiting = state else { return false }
                state = .suspended(continuation)
                return true
            }
            if held {
                arrival.continuation.yield()
            } else {
                continuation.resume()
            }
        }
    }

    /// Finishing the stream wakes a waiter even if the operation returned before reaching the suspension.
    func waitForArrival<Value: Sendable>(during producer: Task<Value, Never>) async throws {
        Task {
            _ = await producer.value
            arrival.continuation.finish()
        }
        var iterator = arrival.stream.makeAsyncIterator()
        guard await iterator.next() != nil else {
            release()
            try Task.checkCancellation()
            throw ProducerFinished()
        }
    }

    func release() {
        let held = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state = .released }
            guard case .suspended(let continuation) = state else { return nil }
            return continuation
        }
        arrival.continuation.finish()
        held?.resume()
    }
}
