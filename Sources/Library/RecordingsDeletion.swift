import Foundation

/// What a deletion of recordings did: what it deleted, and why something is left.
nonisolated struct RecordingsDeletion: Error, Sendable {
    /// Records, by kind.
    struct Counts: Sendable, Equatable {
        var frames = 0
        var spans = 0
        var events = 0
        var chunks = 0
        var sounds = 0
        var markers = 0

        static let zero = Counts()

        static func += (lhs: inout Counts, rhs: Counts) {
            lhs.frames += rhs.frames
            lhs.spans += rhs.spans
            lhs.events += rhs.events
            lhs.chunks += rhs.chunks
            lhs.sounds += rhs.sounds
            lhs.markers += rhs.markers
        }
    }

    /// Why something of the recordings is still in the library or on the disk, as the row of
    /// the request keeps it. The log has the error.
    enum Problem: String, Error, Sendable {
        /// Nothing was deleted: the request could not be stored, or the records of all
        /// recordings could not be cleared.
        case notDeleted
        /// Frames in a movie that capture is still writing.
        case chunksBeingWritten
        case soundBeingRecorded
        case recordsNotDeleted
        /// macOS has not said yet under which other identifiers one of the apps is known. The
        /// request runs again when it has.
        case appsNotIdentified
        case filesNotRemoved
        case spaceNotReclaimed
        case searchIndexNotUpdated
        case pictureDataNotRemoved
    }

    var deleted = Counts()
    /// Why something is left, each reason once, in the order the steps met them.
    private(set) var problems: [Problem] = []

    init(deleted: Counts = Counts(), problem: Problem? = nil) {
        self.deleted = deleted
        if let problem { problems = [problem] }
    }

    init(problems: [Problem]) {
        for problem in problems { note(problem) }
    }

    /// The first reason.
    var problem: Problem? { problems.first }

    /// Whether nothing of the recordings is left, in the library or on the disk.
    var isComplete: Bool { problems.isEmpty }

    mutating func note(_ problem: Problem) {
        if !problems.contains(problem) { problems.append(problem) }
    }
}
