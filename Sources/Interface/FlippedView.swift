import AppKit

/// A view that lays out from the top, as the document of a scroll view whose content
/// starts at the top.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
