import Foundation
import os

/// Runs work that may never come back, and stops waiting for it after a while.
nonisolated enum TimeLimit {
    struct Exceeded: Error {}

    /// The result of `operation`, or `Exceeded` when it has not finished within `limit`.
    /// Work that is given up on is cancelled; work that does not heed cancellation is left
    /// to finish or not, and its result is dropped.
    static func run<Value: Sendable>(
        _ limit: Duration, _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<Value, any Error>?>(initialState: nil)
        @Sendable func finish(_ result: Result<Value, any Error>) {
            let continuation = waiting.withLock { continuation in
                defer { continuation = nil }
                return continuation
            }
            continuation?.resume(with: result)
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiting.withLock { $0 = continuation }
            let work = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
            let timer = Task {
                try await Task.sleep(for: limit)
                finish(.failure(Exceeded()))
                work.withLock { $0 }?.cancel()
            }
            work.withLock {
                $0 = Task {
                    let result: Result<Value, any Error>
                    do { result = .success(try await operation()) } catch { result = .failure(error) }
                    timer.cancel()
                    finish(result)
                }
            }
        }
    }
}
