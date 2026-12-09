import Foundation

/// A thread of its own that runs the work handed to it one piece at a time, at a fixed
/// quality of service.
///
/// It is for calls that block on threads a library makes for itself and gives no quality of
/// service: such threads run at the default one, and a thread that waits on them must not run
/// above it, or it waits on work that the system ranks lower than itself (a priority
/// inversion). A call made from a task cannot promise that: Swift raises the thread a task
/// runs on to the priority of any task that awaits it. A task that awaits work here lends it
/// no priority, so the work runs at the thread's own quality of service, the same as the
/// threads it waits on.
nonisolated final class EngineThread: @unchecked Sendable {
    private let condition = NSCondition()
    /// Guarded by `condition`.
    private var pending: [@Sendable () -> Void] = []

    /// Starts the thread. It runs for the life of the process, so an engine thread is made
    /// once and shared.
    init(name: String, qualityOfService: QualityOfService) {
        let thread = Thread { [self] in serve() }
        thread.name = name
        thread.qualityOfService = qualityOfService
        thread.start()
    }

    /// Runs the work on the thread after the work handed over before it, and returns its result.
    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            submit { continuation.resume(with: Result(catching: work)) }
        }
    }

    /// Hands the work over without waiting for it.
    func submit(_ work: @escaping @Sendable () -> Void) {
        condition.lock()
        pending.append(work)
        condition.signal()
        condition.unlock()
    }

    private func serve() -> Never {
        while true {
            condition.lock()
            while pending.isEmpty { condition.wait() }
            let batch = pending
            pending.removeAll()
            condition.unlock()
            for work in batch { work() }
        }
    }
}
