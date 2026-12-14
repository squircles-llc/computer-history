import AppKit

/// The timeline's scroll view with, over its empty content, the views from which a swipe
/// on a touch screen scrolls it.
///
/// A finger on a touch screen reaches only the gesture recognizers of the view it lands on
/// and of that view's superviews (`Lessons.md`, "Touch reaches only gesture recognizers"),
/// and what scrolls by touch, with the system's momentum and bounce, is the scroll view's own
/// recognizer. So the views are in the scroll view, in `ground`, and do not scroll with it.
class TimelineScrollView: NSScrollView {
    /// Holds the views, over the whole scroll view. A scroll view lays out and hit-tests only
    /// its own parts, so the views are in a plain view, which this class also hit-tests.
    let ground = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(ground)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // A scroll view places its parts here at each change of its size.
    override func tile() {
        super.tile()
        ground.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return ground.hitTest(convert(point, from: superview)) ?? hit
    }
}
