import AppKit

/// The clip view of the timeline's scroll view, which tells a move of its bounds that AppKit
/// makes by itself from a move by scrolling. When the view is given its layer, at the first
/// display of its window, AppKit moves the bounds origin to a whole pixel and posts the change
/// like any other; that move is nobody's scroll.
final class TimelineClipView: NSClipView {
    /// Whether the view is being given its layer, during which AppKit can move its bounds.
    private(set) var isTakingLayer = false

    override var layer: CALayer? {
        get { super.layer }
        set {
            isTakingLayer = true
            defer { isTakingLayer = false }
            super.layer = newValue
        }
    }
}
