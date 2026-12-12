import Foundation
import Synchronization
import Testing
@testable import App

struct AssetThreadTests {
    /// Waits that hold their thread, as an asset reader's and an asset writer's do, more of
    /// them than the Mac has cores, all held at once inside `run`: the tasks' own threads stay
    /// free, so a task of the same priority runs to its end meanwhile. Were the waits on the
    /// tasks' threads, it would never run, and the test's time limit would end it.
    @Test(.timeLimit(.minutes(1)), arguments: [AssetThread.reading, .writing])
    func waitsInsideHoldNoTasksUp(_ thread: AssetThread) async {
        final class Gate: Sendable {
            private let semaphore = DispatchSemaphore(value: 0)
            let entered = Mutex(0)

            /// Holds the thread it is called on until `open` lets it go.
            func pass() { semaphore.wait() }
            func open(_ count: Int) { for _ in 0..<count { semaphore.signal() } }
        }
        let gate = Gate()
        let count = 3 * ProcessInfo.processInfo.activeProcessorCount
        let held = Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<count {
                    group.addTask(priority: .userInitiated) {
                        gate.entered.withLock { $0 += 1 }
                        await thread.run { gate.pass() }
                    }
                }
            }
        }
        while gate.entered.withLock({ $0 }) < count { await Task.yield() }
        await Task.detached(priority: .userInitiated) {}.value
        gate.open(count)
        await held.value
    }
}
