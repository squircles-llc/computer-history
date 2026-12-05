import AppKit
import QuartzCore

/// The timeline: a track of app sessions that scrolls under the middle of the view,
/// where the moment shown is. The track marks it with the nearest tick of its scale.
///
/// Scrolling is done by a standard `NSScrollView`, so distance, momentum and the bounce at
/// the ends are the system's own. The playhead offset is simply the scroll position. The
/// scroll view's content is an empty view as long as the timeline; `TimelineTrackView`
/// lies over the scroll view and draws what is at the scroll position.
///
/// Scrolling skips pauses in recording, so a swipe travels through what was recorded: a
/// scroll that enters a pause carries on at its far side with all its momentum, and the
/// drawing glides there. Dragging does not: the timeline
/// follows the pointer through everything. Each pause wide enough has a
/// `TimelineGapButton` at either edge that goes across it.
final class TimelineStripView: NSView {
    var layout: TimelineLayout {
        get { track.layout }
        set { preservingPlayheadOffset { track.layout = newValue } }
    }

    var pointsPerSecond: CGFloat {
        get { track.pointsPerSecond }
        set { preservingPlayheadOffset { track.pointsPerSecond = newValue } }
    }

    /// The offset under the playhead, at the horizontal center of the view. Setting it
    /// scrolls the timeline there; scrolling by the user changes it and calls `onScroll`.
    var playheadOffset: TimeInterval {
        get { TimeInterval(scrollView.contentView.bounds.minX / track.pointsPerSecond) }
        set {
            isScrollingProgrammatically = true
            defer { isScrollingProgrammatically = false }
            scrollView.contentView.scroll(to: NSPoint(x: CGFloat(newValue) * track.pointsPerSecond, y: 0))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    var starredOffsets: [TimeInterval] {
        get { track.starredOffsets }
        set { track.starredOffsets = newValue }
    }

    /// Called when the user scrolls or drags the timeline, with the new playhead offset.
    /// While the timeline bounces at an end the offset can lie outside the timeline.
    var onScroll: ((TimeInterval) -> Void)?

    /// The standard scroll view that does all the scrolling.
    let scrollView = NSScrollView()
    private let extent = ExtentView()
    private let track = TimelineTrackView()
    private var isScrollingProgrammatically = false
    private var isDragging = false
    /// Whether the scroll under way is a step made with a key.
    private var isStepping = false
    /// The glide across a pause in progress: how far the drawing was behind the scroll
    /// position when it began, and when that was.
    private var glide: (distance: CGFloat, start: CFTimeInterval)?
    private var glideLink: CADisplayLink?
    private static let glideDuration: CFTimeInterval = 0.3
    /// The buttons at the edges of the pauses in view, reused as pauses scroll in and out.
    private var gapButtons: [TimelineGapButton.Direction: [TimelineGapButton]] = [:]
    /// The offset before the latest scroll, which tells the direction of the next one.
    private var previousOffset: TimeInterval = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollView.documentView = extent
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        addSubview(scrollView)
        track.frame = bounds
        track.autoresizingMask = [.width, .height]
        track.onDrag = { [weak self] in self?.drag(toScrollX: $0) }
        // A click goes to the moment clicked, or from a pause, where there is nothing to
        // show, to the nearest recording. The timeline glides there.
        track.onSelectOffset = { [weak self] in
            guard let self else { return }
            skip(to: layout.nearestRecordedOffset(to: $0))
        }
        addSubview(track)

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clipViewDidScroll() }
        }
        updateGeometry()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Geometry follows the view's size. (`layout` names the timeline layout here, so the
    // size is tracked where it is set instead of in the layout pass.)
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateGeometry()
    }

    private func updateGeometry() {
        // Half the visible width of empty track at each end lets both ends reach the playhead.
        if track.leadingInset != bounds.width / 2 || extent.frame.height != bounds.height {
            preservingPlayheadOffset { track.leadingInset = bounds.width / 2 }
        }
    }

    // The track covers the scroll view, so scrolling over it arrives here.
    override func scrollWheel(with event: NSEvent) {
        scroll(with: event)
    }

    /// Moves the timeline with the pointer during a drag.
    private func drag(toScrollX x: CGFloat) {
        isDragging = true
        defer { isDragging = false }
        scrollView.contentView.scroll(to: NSPoint(x: x, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Scrolls the timeline with a scroll-wheel event received elsewhere, as if the event
    /// had happened over the timeline. Vertical scrolling moves the timeline as well.
    func scroll(with event: NSEvent) {
        scrollView.scrollWheel(with: Self.horizontal(event))
    }

    /// Scrolls the timeline by a distance, for the arrow keys. Like the user's own
    /// scrolling it skips pauses in recording and reports the new position.
    func scroll(byPoints points: CGFloat) {
        let clipView = scrollView.contentView
        let maximumX = max(track.contentWidth - bounds.width, 0)
        // A key press is a step, not a movement: it lands across a pause without a glide.
        isStepping = true
        defer { isStepping = false }
        clipView.scroll(to: NSPoint(x: min(max(clipView.bounds.minX + points, 0), maximumX), y: 0))
        scrollView.reflectScrolledClipView(clipView)
    }

    /// Runs a change to the track's geometry and scrolls so the same moment stays under
    /// the playhead afterwards.
    private func preservingPlayheadOffset(_ change: () -> Void) {
        let offset = playheadOffset
        // Resizing the content makes the scroll view adjust its position, which must not
        // be taken for the user scrolling: the position means another moment until it is
        // restored below.
        isScrollingProgrammatically = true
        change()
        extent.setFrameSize(NSSize(width: track.contentWidth, height: bounds.height))
        playheadOffset = offset
        placeGapButtons()
    }

    /// Goes to an offset with a glide, and reports it like a scroll by the user.
    func skip(to offset: TimeInterval) {
        let origin = track.scrollX
        playheadOffset = min(max(offset, 0), layout.duration)
        glide(from: origin)
        onScroll?(playheadOffset)
    }

    /// Lets the drawing catch up with a scroll position that has just jumped.
    ///
    /// The scroll position itself moves at once, so the scroll view never stops: a swipe
    /// keeps its momentum across a pause, and the frame shown is already the one arrived
    /// at. Only the picture of the timeline travels the distance.
    /// - Parameter origin: The scroll position before the jump.
    private func glide(from origin: CGFloat) {
        // Without a window on screen there is no display to pace the glide.
        guard window?.isVisible == true else { return }
        // Measured from what is drawn now, so a glide that interrupts another carries on from it.
        let distance = origin + track.displayShift - scrollView.contentView.bounds.minX
        glide = (distance, CACurrentMediaTime())
        track.displayShift = distance
        placeGapButtons()
        if glideLink == nil {
            let link = displayLink(target: self, selector: #selector(advanceGlide))
            link.add(to: .main, forMode: .common)
            glideLink = link
        }
    }

    @objc private func advanceGlide() {
        guard let glide else { return }
        let progress = min((CACurrentMediaTime() - glide.start) / Self.glideDuration, 1)
        // Fast at first and settling at the end, like something arriving.
        track.displayShift = progress < 1 ? glide.distance * CGFloat(pow(1 - progress, 3)) : 0
        placeGapButtons()
        if progress == 1 {
            self.glide = nil
            glideLink?.invalidate()
            glideLink = nil
        }
    }

    /// Puts a button at each edge in view of every pause that has room for the two.
    private func placeGapButtons() {
        let margin: CGFloat = 4
        let width = TimelineGapButton.size.width
        var used: [TimelineGapButton.Direction: Int] = [:]
        func place(_ direction: TimelineGapButton.Direction, minX: CGFloat, destination: TimeInterval) {
            guard minX < bounds.width, minX + width > 0 else { return }
            let index = used[direction, default: 0]
            used[direction] = index + 1
            if index == gapButtons[direction, default: []].count {
                let button = TimelineGapButton(direction: direction)
                button.onSkip = { [weak self] in self?.skip(to: $0) }
                addSubview(button)
                gapButtons[direction, default: []].append(button)
            }
            guard let button = gapButtons[direction]?[index] else { return }
            button.destination = destination
            button.isHidden = false
            button.setFrameOrigin(NSPoint(x: minX.rounded(), y: ((bounds.height - TimelineGapButton.size.height) / 2).rounded()))
        }
        for gap in layout.gaps {
            let minX = track.x(for: gap.lowerBound)
            let maxX = track.x(for: gap.upperBound)
            guard maxX > 0, minX < bounds.width, maxX - minX >= 2 * (width + margin) + margin else { continue }
            // Forward from where recording stopped, back from where it resumed.
            place(.forward, minX: minX + margin, destination: gap.upperBound)
            place(.backward, minX: maxX - margin - width, destination: gap.lowerBound)
        }
        for (direction, buttons) in gapButtons {
            for button in buttons[used[direction, default: 0]...] { button.isHidden = true }
        }
    }

    private func clipViewDidScroll() {
        defer {
            track.scrollX = scrollView.contentView.bounds.minX
            previousOffset = playheadOffset
            placeGapButtons()
        }
        guard !isScrollingProgrammatically else { return }
        if !isDragging {
            // A scroll that enters a pause carries on from the pause's far side, where
            // the scroll view applies the rest of the gesture; the drawing glides there.
            let destination = layout.skippingGaps(from: previousOffset, to: playheadOffset)
            if destination != playheadOffset {
                let origin = track.scrollX
                playheadOffset = destination
                if !isStepping { glide(from: origin) }
            }
        }
        onScroll?(playheadOffset)
    }

    /// The same event with its vertical movement turned into horizontal movement when
    /// the gesture is mostly vertical, so swiping up or down scrubs the timeline too.
    static func horizontal(_ event: NSEvent) -> NSEvent {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let copy = event.cgEvent?.copy() else { return event }
        // Read all three forms of the vertical delta before writing any: setting the line
        // delta makes the event recompute the other two, which would lose them.
        let lines = copy.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let fixed = copy.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let points = copy.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        copy.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        copy.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lines)
        copy.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        copy.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fixed)
        copy.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
        copy.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: points)
        return NSEvent(cgEvent: copy) ?? event
    }
}

/// The scroll view's content: nothing but the timeline's length.
private final class ExtentView: NSView {
    // The scroll view must move its content while events arrive, not ahead of them on
    // its own, so that a scroll can be redirected across a pause as it happens.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }
}
