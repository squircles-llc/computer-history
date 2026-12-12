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
    enum Problem: Error {
        /// Frames in a chunk that capture is still writing, which cannot be written again
        /// yet. Sealing the open chunks first (`CaptureController.sealForViewing()`) leaves none.
        case chunksBeingWritten(count: Int, frameCount: Int)
        /// A chunk that could not be written again without the frames. It is as it was: its
        /// frames, the apps' and the others', and the windows they show.
        case chunksNotRewritten(count: Int, frameCount: Int, error: any Error)
        /// The transaction that deletes the records failed.
        case recordsNotDeleted(error: any Error)
        /// The library keeps a durable note until the files match the remaining pictures.
        case pictureVectorsNotRemoved(error: any Error)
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
        case soundBeingRecorded(soundCount: Int)
        case soundNotDeleted(error: any Error)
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

    /// Deleting the same rows again cannot repair an unavailable picture store.
    var awaitsPictureCleanup: Bool {
        commit == .complete && remaining == .zero && !problems.isEmpty && problems.allSatisfy {
            if case .pictureVectorsNotRemoved = $0 { return true }
            return false
        }
    }

    static func failed(_ error: any Error) -> Self {
        Self(commit: .none, deleted: .zero, remaining: nil, problems: [.recordsNotDeleted(error: error)])
    }
}
