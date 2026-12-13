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
            case inserted(Library.ActivityCommit, index: Int)
            case failed
        }

        private let state = Mutex(State.pending)

        var didFail: Bool {
            state.withLock {
                switch $0 {
                case .pending: false
                case .inserted(let commit, _): commit.outcome == .rolledBack
                case .failed: true
                }
            }
        }

        func fail() {
            state.withLock { $0 = .failed }
        }

        func inserted(in commit: Library.ActivityCommit, at index: Int) {
            state.withLock { $0 = .inserted(commit, index: index) }
        }

        /// A writer that failed to finish can still have saved part of the movie.
        func recovered(frameCount: Int) {
            state.withLock {
                if case .inserted(_, let index) = $0, index >= frameCount { $0 = .failed }
            }
        }
    }
}
