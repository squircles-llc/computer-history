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
nonisolated final class QueueTaskExecutor: TaskExecutor {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}
