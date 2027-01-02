import Dispatch

/// Runs the tasks that prefer it on a queue with a thread of its own, apart from the
/// threads that all other tasks share.
///
/// Swift's tasks share as many threads as the Mac has cores, and the system gives them no
/// more when some of them wait. A call that waits inside itself for work done elsewhere
/// holds one of them; when every one is held, no task of that priority or below runs, and
/// the system's own queues of those priorities get no thread either, so the work waited
/// for is never done. What waits like that, and what must go on whatever the tasks do,
/// prefers an executor of this kind (`withTaskExecutorPreference`, `Task(executorPreference:)`):
/// the code of the task that belongs to no actor then runs here, one piece at a time.
///
/// Each piece runs at its task's priority, as the shared threads run it. The queue itself
/// has no quality of service, and a piece given to it with `async` would otherwise run at
/// that of the thread that happened to give it. A piece of higher priority given behind
/// pieces of lower priority raises the queue until it is reached, as the system does for
/// any serial queue. A task raised while its piece waits in the queue is not raised there:
/// the runtime tells no executor of a raise, so the piece runs at the priority it was given
/// with, and the task's next piece at the raised one.
nonisolated final class QueueTaskExecutor: TaskExecutor {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let qos = Self.qualityOfService(of: job.priority)
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async(qos: qos) { job.runSynchronously(on: executor) }
    }

    /// Runs `work` here, at the priority of the task that runs it, and at any it is raised to
    /// meanwhile.
    func run<Value, Failure: Error>(_ work: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        // The runtime tells no executor of a raise.
        try await withTaskPriorityEscalationHandler { () async throws(Failure) -> Value in
            try await withTaskExecutorPreference(self, operation: work)
        } onPriorityEscalated: { _, priority in
            self.raise(to: priority)
        }
    }

    /// Raises the queue to `priority` until what it runs now and what waits in it are done,
    /// as a piece of that priority given behind them does. For a task raised while its piece
    /// runs here: the runtime tells no executor of a raise, and the task's handler of raises
    /// (`withTaskPriorityEscalationHandler`) passes it on with this.
    func raise(to priority: TaskPriority) {
        queue.async(qos: Self.qualityOfService(of: priority.rawValue)) {}
    }

    /// The quality of service that a task's priority stands for: Swift's priorities are the
    /// system's quality-of-service classes by value.
    static func qualityOfService(of priority: JobPriority) -> DispatchQoS {
        qualityOfService(of: priority.rawValue)
    }

    private static func qualityOfService(of priority: UInt8) -> DispatchQoS {
        guard let qosClass = DispatchQoS.QoSClass(rawValue: qos_class_t(rawValue: UInt32(priority))) else { return .unspecified }
        return DispatchQoS(qosClass: qosClass, relativePriority: 0)
    }
}
