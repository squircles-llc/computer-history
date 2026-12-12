import Foundation

/// Committed changes are independent of work still needed on disk.
nonisolated struct RecordingsDeletion: Error {
    enum Commit: Sendable {
        case none, partial, complete
    }

    /// Records, by kind.
    struct Counts: Sendable, Equatable {
        var frames = 0
        var spans = 0
        var events = 0
        var chunks = 0
        var sounds = 0
        var markers = 0
        /// Rows of what is kept of apps: their looks and what Apple's lookup said of them.
        var applications = 0

        static let zero = Counts()
    }

    /// Why something of the recordings is still in the library, or still on the disk.
    enum Problem: Sendable {
        /// Frames in a chunk that capture is still writing, which cannot be written again
        /// yet. Sealing the open chunks first (`CaptureController.sealForViewing()`) leaves none.
        case chunksBeingWritten(count: Int, frameCount: Int)
        /// A chunk that could not be written again without the frames. It is as it was: its
        /// frames, the apps' and the others', and the windows they show.
        case chunksNotRewritten(count: Int, frameCount: Int, error: any Error)
        /// The transaction that deletes the records failed.
        case recordsNotDeleted(error: any Error)
        /// The vectors of the deleted pictures could not be removed, or the space of the deleted
        /// rows could not be given back to the disk; both are done again when the library is
        /// next opened.
        case cleanUpNotFinished(error: any Error)
        case filesNotRemoved(count: Int, error: any Error)
        case journalNotUpdated(error: any Error)
        case checkpointBlocked(count: Int)
        case spaceNotReclaimed(error: any Error)
        case wordIndexNotUpdated(error: any Error)
        case entryVectorsNotRemoved(error: any Error)
        /// States of the apps that still hold (a window still open, a selection still made)
        /// stay until the activity log ends them; deleting the apps' recordings again then
        /// deletes them.
        case statesStillHold(spanCount: Int)
        /// What remains could not be counted.
        case remainderNotCounted(error: any Error)

        var isFileRemoval: Bool {
            switch self {
            case .filesNotRemoved, .journalNotUpdated, .checkpointBlocked: true
            default: false
            }
        }
    }

    let commit: Commit
    /// What was deleted, counted as each step was committed.
    let deleted: Counts
    /// What the library still holds after the last step, `nil` when it
    /// could not be counted.
    let remaining: Counts?
    /// Why something remains, in the order the steps met them.
    var problems: [Problem]

    /// Whether nothing of the recordings is left, in the library or on the disk.
    var isComplete: Bool { commit == .complete && remaining == .zero && problems.isEmpty }

    static func failed(_ error: any Error) -> Self {
        Self(commit: .none, deleted: .zero, remaining: nil, problems: [.recordsNotDeleted(error: error)])
    }
}
