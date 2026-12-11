import Dispatch
import Testing
@testable import App

/// A queue's executor runs each task at the task's own priority, not at that of the thread
/// that happened to give it the task.
struct QueueTaskExecutorTests {
    @Test(.timeLimit(.minutes(1))) func aQueueExecutorRunsEachTaskAtItsPriority() async {
        let executor = QueueTaskExecutor(label: "QueueTaskExecutorTests")
        for priority in [TaskPriority.background, .utility, .userInitiated] {
            let (seen, see) = AsyncStream.makeStream(of: UInt32.self)
            // Begun from this test's thread, whatever its quality of service.
            Task(executorPreference: executor, priority: priority) { see.yield(qos_class_self().rawValue) }
            var iterator = seen.makeAsyncIterator()
            #expect(await iterator.next() == UInt32(priority.rawValue))
        }
    }
}
