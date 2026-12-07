import CoreGraphics

/// The window in front at the moment a frame was captured: its span in the log, and what
/// the text indexer needs to know about it.
nonisolated struct FrontWindow: Sendable, Equatable {
    let spanID: Int64
    let title: String?
    /// The window's frame in global display coordinates, when it is known.
    let frame: CGRect?
}
