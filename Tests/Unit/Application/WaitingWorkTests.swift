import Synchronization
import Testing
@testable import App

struct WaitingWorkTests {
    /// The system's scheduler raises an exception when it is asked outside a run. Work
    /// that still asks after its run has ended is told to stop, and the scheduler is not asked.
    @Test func theSchedulerIsAskedOnlyWhileTheRunGoesOn() {
        let asked = Atomic(0)
        let deferral = WaitingWork.Deferral {
            asked.add(1, ordering: .relaxed)
            return false
        }
        #expect(!deferral.shouldDefer)
        #expect(asked.load(ordering: .relaxed) == 1)
        deferral.end()
        #expect(deferral.shouldDefer)
        #expect(deferral.shouldDefer)
        #expect(asked.load(ordering: .relaxed) == 1)
    }
}
