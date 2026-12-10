import Synchronization

/// The latest state of screen capture, shared by the part that captures and the parts that
/// report it.
nonisolated final class CaptureStateBox: Sendable {
    private let state = Mutex(CaptureController.State.paused)

    var current: CaptureController.State { state.withLock { $0 } }

    func set(_ newState: CaptureController.State) {
        state.withLock { $0 = newState }
    }
}
