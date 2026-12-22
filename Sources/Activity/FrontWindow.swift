import CoreGraphics

/// The window in front on a frame's display at the moment the frame was captured: its span in the log, and what
/// the text indexer needs to know about it.
nonisolated struct FrontWindow: Sendable {
    /// A desktop without a foreground window is a valid observation. A read
    /// interrupted by a recording change says nothing about the captured pixels.
    enum Observation: Sendable {
        case observed(FrontWindow?)
        case invalidated
        /// The activity log cannot store what it observes, so the frame has no window to be
        /// stored with either.
        case notStored(any Error)
    }

    let spanID: Int64
    /// The window's frame in global display coordinates, when it is known.
    let frame: CGRect?
    /// The transaction that supplied a new span ID. Already committed spans need none.
    var commit: Library.ActivityCommit?
    /// Replay the original observation by its stable identifier. Reading the
    /// screen again could put another window in front of these pixels.
    var replay: (@Sendable () async -> Int64?)?

    func afterRollbackIfNeeded() async throws -> FrontWindow {
        guard commit?.outcome == .rolledBack else { return self }
        guard let id = await replay?() else { throw Library.ActivityWriteLost() }
        return FrontWindow(spanID: id, frame: frame)
    }
}
