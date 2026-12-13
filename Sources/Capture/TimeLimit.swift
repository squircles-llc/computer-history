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

        /// The waiter can give up while the operation is still running. Count the operation
        /// until it actually returns, so the next frame need not queue behind abandoned work.
        private let serial = OSAllocatedUnfairLock(initialState: 0)
        private let parallel = OSAllocatedUnfairLock(initialState: 0)

        func hasWorkInFlight(inParallel: Bool = false) -> Bool {
            (inParallel ? parallel : serial).withLock { $0 != 0 }
        }

        /// Count each operation on the executor chosen for it. The order can change
        /// between requests if the caller's priority changes.
        func run<Value: Sendable>(inParallel: Bool = false, _ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
            let operations = inParallel ? parallel : serial
            operations.withLock { $0 += 1 }
            return try await TimeLimit.run(duration, on: clock) {
                defer { operations.withLock { $0 -= 1 } }
                try Task.checkCancellation()
                return try await operation()
            }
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
        let tasks = OSAllocatedUnfairLock(initialState: Tasks())
        @Sendable func stop(with error: any Error) {
            finish(.failure(error))
            let (timer, work) = tasks.withLock { ($0.timer, $0.work) }
            timer?.cancel()
            work?.cancel()
        }
        return try await withTaskCancellationHandler {
            try await withTaskPriorityEscalationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiting.withLock { $0 = continuation }
                    tasks.withLock { made in
                        // The work is the waiting task's own, so it runs at that task's priority:
                        // the one it has now, a raise included (a task made without a priority
                        // takes the base priority of the task that makes it, not its raise), and
                        // any it is raised to later. A raise is noted under the same lock, so
                        // none is lost while the tasks are made.
                        let priority = max(Task.currentPriority, made.raise ?? Task.currentPriority)
                        made.timer = Task(priority: priority) {
                            try await clock.sleep(for: limit)
                            stop(with: Exceeded())
                        }
                        made.work = Task(priority: priority) {
                            let result: Result<Value, any Error>
                            do { result = .success(try await operation()) } catch { result = .failure(error) }
                            tasks.withLock { $0.timer }?.cancel()
                            finish(result)
                        }
                    }
                    // Cancelled before the work began: the handler found nothing to stop.
                    if Task.isCancelled { stop(with: CancellationError()) }
                }
            } onPriorityEscalated: { _, priority in
                let (timer, work) = tasks.withLock { made in
                    made.raise = max(made.raise ?? priority, priority)
                    return (made.timer, made.work)
                }
                timer?.escalatePriority(to: priority)
                work?.escalatePriority(to: priority)
            }
        } onCancel: {
            stop(with: CancellationError())
        }
    }

    /// The tasks of one wait, and the highest priority the waiting task was raised to.
    private struct Tasks {
        var timer: Task<Void, any Error>?
        var work: Task<Void, Never>?
        var raise: TaskPriority?
    }
}
