import Foundation
import os

/// Runs work that may never come back, and stops waiting for it after a while.
nonisolated enum TimeLimit {
    struct Exceeded: Error {}

    /// A limit for each of several pieces of work, on a clock.
    struct Bound: Sendable {
        let duration: Duration
        /// The clock `duration` is measured on; a test gives one it moves itself.
        let clock: any Clock<Duration>

        /// The result of `operation`, within the limit (`run(_:on:_:)`).
        func run<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
            try await TimeLimit.run(duration, on: clock, operation)
        }
    }

    /// The result of `operation`, or `Exceeded` when it has not finished within `limit`, or
    /// `CancellationError` at once when the task that waits is cancelled. Work that is given
    /// up on is cancelled; work that does not heed cancellation is left to finish or not, and
    /// its result is dropped.
    /// - Parameter clock: The clock `limit` is measured on; a test gives one it moves itself.
    static func run<Value: Sendable>(
        _ limit: Duration, on clock: any Clock<Duration>, _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<Value, any Error>?>(initialState: nil)
        @Sendable func finish(_ result: Result<Value, any Error>) {
            let continuation = waiting.withLock { continuation in
                defer { continuation = nil }
                return continuation
            }
            continuation?.resume(with: result)
        }
        // The work and its timer run apart from the task that waits, so that waiting can end
        // whether or not the work heeds cancellation.
        let work = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let timer = OSAllocatedUnfairLock<Task<Void, any Error>?>(initialState: nil)
        @Sendable func stop(with error: any Error) {
            finish(.failure(error))
            timer.withLock { $0 }?.cancel()
            work.withLock { $0 }?.cancel()
        }
        return try await withTaskCancellationHandler {
            // The work is the waiting task's own, so it follows that task's priority when it is raised.
            try await withTaskPriorityEscalationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.withLock { $0 = continuation }
                timer.withLock {
                    $0 = Task {
                        try await clock.sleep(for: limit)
                        stop(with: Exceeded())
                    }
                }
                work.withLock {
                    $0 = Task {
                        let result: Result<Value, any Error>
                        do { result = .success(try await operation()) } catch { result = .failure(error) }
                        timer.withLock { $0 }?.cancel()
                        finish(result)
                    }
                }
                // Cancelled before the work began: the handler found nothing to stop.
                if Task.isCancelled { stop(with: CancellationError()) }
            }
            } onPriorityEscalated: { _, priority in
                work.withLock { $0 }?.escalatePriority(to: priority)
            }
        } onCancel: {
            stop(with: CancellationError())
        }
    }
}
