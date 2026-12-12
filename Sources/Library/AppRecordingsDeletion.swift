import Foundation

/// What `Library.deleteRecordings(ofApps:)` deleted of some apps' recordings, what of them
/// is still in the library, and why.
nonisolated struct AppRecordingsDeletion: Sendable {
    /// Records of the apps, by kind.
    struct Counts: Sendable, Equatable {
        /// Frames taken while one of the apps was in front on the frame's display.
        var frames = 0
        /// The apps' windows, their windows' text, what they played and their other states.
        var spans = 0
        /// What was typed and clicked in the apps, and their other events.
        var events = 0

        static let zero = Counts()
    }

    /// Why something of the apps' recordings is still in the library, or still on the disk.
    enum Problem: Sendable {
        /// Frames in a chunk that capture is still writing, which cannot be written again
        /// yet. Sealing the open chunks first (`CaptureController.sealForViewing()`) leaves none.
        case chunkBeingWritten(chunkID: Int64, frameCount: Int)
        /// A chunk that could not be written again without the frames. It is as it was: its
        /// frames, the apps' and the others', and the windows they show.
        case chunkNotRewritten(chunkID: Int64, frameCount: Int, error: any Error)
        /// The apps' activity records and the text that only deleted records showed could not
        /// be deleted; they are as they were.
        case recordsNotDeleted(error: any Error)
        /// The vectors of the deleted pictures could not be removed, or the space of the deleted
        /// rows could not be given back to the disk; both are done again when the library is
        /// next opened.
        case cleanUpNotFinished(error: any Error)
        /// A file that the library no longer names could not be removed from the disk, by its
        /// path in the library's folder. It is tried again whenever the library deletes files,
        /// and when it is opened.
        case fileNotRemoved(path: String, error: any Error)
        /// States of the apps that still hold (a window still open, a selection still made)
        /// stay until the activity log ends them; deleting the apps' recordings again then
        /// deletes them.
        case statesStillHold(spanCount: Int)
        /// What remains could not be counted.
        case remainderNotCounted(error: any Error)
    }

    /// What was deleted, counted as each step was committed.
    let deleted: Counts
    /// What the library still holds of the apps, counted after the last step; `nil` when it
    /// could not be counted.
    let remaining: Counts?
    /// Why something remains, in the order the steps met them.
    let problems: [Problem]

    /// Whether nothing of the apps' recordings is left, in the library or on the disk.
    var isComplete: Bool { remaining == .zero && problems.isEmpty }
}
