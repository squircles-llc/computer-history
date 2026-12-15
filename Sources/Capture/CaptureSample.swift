import CoreGraphics
import CoreVideo
import Foundation
import Synchronization

/// One captured image of a display.
nonisolated struct CaptureSample: Sendable {
    let pixelBuffer: CVReadOnlyPixelBuffer
    let displayID: CGDirectDisplayID
    let date: Date
    /// Pixels per point of the display.
    var scale: Double? = nil

    /// The recorder keeps only its latest submission's outcome per display. A late
    /// failure cannot invalidate the comparison for another image or capture round.
    let outcome = Outcome()

    /// Failure can arrive during submission or later on the writer. The comparison
    /// can proceed without waiting for either and without retaining the sample.
    final class Outcome: Sendable {
        private enum State {
            case pending
            case inserted(Library.ActivityCommit)
            case failed
        }

        private let state = Mutex(State.pending)

        var didFail: Bool {
            state.withLock {
                switch $0 {
                case .pending: false
                case .inserted(let commit): commit.outcome == .rolledBack
                case .failed: true
                }
            }
        }

        /// Has the display's image taken again, even if it has not changed.
        func fail() {
            state.withLock { $0 = .failed }
        }

        func inserted(in commit: Library.ActivityCommit) {
            state.withLock {
                if case .pending = $0 { $0 = .inserted(commit) }
            }
        }
    }
}
