import CoreGraphics

/// The window in front at the moment a frame was captured: its span in the log, and what
/// the text indexer needs to know about it.
nonisolated struct FrontWindow: Sendable, Equatable {
    /// A desktop without a foreground window is a valid observation. A read
    /// interrupted by a recording change says nothing about the captured pixels.
    enum Observation: Sendable {
        case observed(FrontWindow?)
        case invalidated
    }

    let spanID: Int64
    /// The window's frame in global display coordinates, when it is known.
    let frame: CGRect?
    /// The transaction that supplied a new span ID. Already committed spans need none.
    var commit: Library.ActivityCommit?
}
