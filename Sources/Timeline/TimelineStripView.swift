import AppKit
import QuartzCore

/// The timeline: a track of app sessions that scrolls under the middle of the view,
/// where the moment shown is. The track shows it by the nearest tick of its scale, the playhead tick.
///
/// Scrolling is done by a standard `NSScrollView`, so distance, momentum and the bounce at
/// the ends are the system's own. The playhead offset is simply the scroll position. The
/// scroll view's content is an empty view as long as the timeline; `TimelineTrackView`
/// lies over the scroll view and draws what is at the scroll position.
///
/// Pauses in recording scroll by like everything else, at their real length. A swipe is
/// only kept from coming to rest in one: when its momentum begins, the scroll view asks
/// where it should end, and an end inside a pause is moved to the nearer edge of that
/// pause. A scroll that begins in the pause ends at the edge it heads for instead: from
/// one edge it crosses to the other, as a flick in a paging scroll view goes to the
/// next page, and one that turns back partway goes back. A scroll that stops in a
/// pause without momentum glides to an edge by the same rule, and zooming that leaves
/// the playhead in a pause is followed by a glide to the nearer edge. Dragging does
/// neither: the timeline follows the pointer and stays where it is let go. Each pause
/// wide enough has a `TimelineGapButton` at either edge that goes across it.
final class TimelineStripView: NSView {
    var layout: TimelineLayout {
        get { track.layout }
        set { setLayout(newValue, followingPresent: false) }
    }

    /// Resizing the document and placing the playhead are one move. A new layout
    /// can move the start, so preserve a date, not an offset, away from Now.
    func setLayout(_ layout: TimelineLayout, followingPresent: Bool) {
        let date = track.layout.clockDate(at: playheadOffset)
        let offset = followingPresent ? layout.duration : layout.offset(for: date)
        updateGeometry(at: offset, as: followingPresent ? .clock : .continuous) {
            track.layout = layout
        }
    }

    var pointsPerSecond: CGFloat {
        get { track.pointsPerSecond }
        set { updateGeometry(at: playheadOffset) { track.pointsPerSecond = newValue } }
    }

    /// The offset under the playhead, at the horizontal center of the view. Setting it
    /// scrolls the timeline there; scrolling by the user changes it and calls `onScroll`.
    var playheadOffset: TimeInterval {
        get { TimeInterval(scrollView.contentView.bounds.minX / track.pointsPerSecond) }
        set {
            // Nothing was seen passing on the way there.
            let distance = CGFloat(newValue) * track.pointsPerSecond - scrollView.contentView.bounds.minX
            place(at: newValue, as: abs(distance) >= 1 ? .jump : .continuous)
        }
    }

    /// Returns once the bars are drawn as they will be seen, for a window not yet on screen.
    func barsMade() async { await track.barsMade() }

    /// Places the timeline at an offset as the recording that plays does, at each refresh
    /// of the display. Only the scroll position changes, by any part of a point: the
    /// scroll view keeps a position between two pixels, and the track draws what lies
    /// there. This is not a movement by the user, so `onScroll` is not called, and not a
    /// jump, so the ticks passed leave their trail.
    func follow(_ offset: TimeInterval) {
        place(at: offset)
    }

    /// Scrolls to an offset without taking it for scrolling by the user.
    private func place(at offset: TimeInterval, as move: TimelineTrackView.Move = .continuous) {
        isScrollingProgrammatically = true
        placement = move
        defer {
            isScrollingProgrammatically = false
            placement = .continuous
        }
        scrollView.contentView.scroll(to: NSPoint(x: CGFloat(offset) * track.pointsPerSecond, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    var markerOffsets: [TimeInterval] {
        get { track.markerOffsets }
        set { track.markerOffsets = newValue }
    }

    /// How the playhead came to a new offset.
    enum Movement {
        /// By scrolling or dragging, through everything on the way.
        case continuous
        /// At once: a click, a button, a step made with a key.
        case jump
    }

    /// Called when the user scrolls, drags or steps the timeline or goes to a moment on
    /// it, with the new playhead offset. While the timeline bounces at an end the offset
    /// can lie outside the timeline.
    var onScroll: ((TimeInterval, Movement) -> Void)?

    /// Called when the user takes hold of the timeline, before it has moved: the scroll
    /// view's live scroll begins, or the pointer is pressed on the timeline. From then
    /// until `onRest` the timeline's position is the user's.
    var onHold: (() -> Void)?

    /// Called when a movement of the timeline by the user has come to rest and the system
    /// says so: the scroll view's live scroll has ended, with its momentum, or the user
    /// has let go of the timeline after a drag or a click.
    var onRest: (() -> Void)?

    /// Called when VoiceOver moves the timeline one step, forward in time (`true`) or back.
    var onAccessibilityStep: ((Bool) -> Void)?

    /// Whether the movement under way is one whose end `onRest` tells. A wheel that turns
    /// in steps, and input that comes without the phases of a gesture, have no end that
    /// the system announces.
    var announcesRest: Bool { isLiveScrolling || isHoldingTrack }

    /// A change to the extent of the scroll view must not disturb a gesture or a glide.
    var isMoving: Bool { announcesRest || glide != nil }

    /// The standard scroll view that does all the scrolling.
    let scrollView = NSScrollView()
    private let clipView = TimelineClipView()
    private let extent = ExtentView()
    private let track: TimelineTrackView
    /// Whether a jump glides, or with Reduce Motion is drawn at once.
    private let motion: Motion
    private var isScrollingProgrammatically = false
    /// How the track is to take the scroll position that `place(at:as:)` sets.
    private var placement: TimelineTrackView.Move = .continuous
    private var isDragging = false
    /// Whether the scroll view is in a live scroll: between its two notifications.
    private var isLiveScrolling = false
    /// Whether the user holds the timeline pressed.
    private var isHoldingTrack = false
    /// Whether the scroll under way is a step made with a key.
    private var isStepping = false
    /// The glide in progress, after a jump.
    private var glide: TimelineGlide?
    private var glideLink: CADisplayLink?
    /// The buttons at the edges of the pauses in view, reused as pauses scroll in and out.
    private var gapButtons: [TimelineGapButton.Direction: [TimelineGapButton]] = [:]
    /// The offset before the latest scroll, which tells the direction of the next one.
    private var previousOffset: TimeInterval = 0
    /// Where the scroll under way, or the latest one, began.
    private var liveScrollOrigin: TimeInterval?
    /// Keep the first axis through momentum. A diagonal tail must not briefly send
    /// a horizontal swipe the opposite way as the horizontal delta approaches zero.
    private var isVerticalSwipe: Bool?
    private var initialMovement = CGPoint.zero
    private var activeScroll: NSEvent?

    /// - Parameter motion: Whether jumps glide and ticks settle, or with Reduce Motion are drawn at once.
    init(frame frameRect: NSRect = .zero, motion: Motion) {
        self.motion = motion
        track = TimelineTrackView(motion: motion)
        super.init(frame: frameRect)
        // Time runs left to right in every language, as in the system's media controls: the
        // strip, its scrolling and the bars on it are not mirrored for a language written
        // from right to left. The controls around it are.
        for view in [self, scrollView, clipView, extent, track] as [NSView] { view.userInterfaceLayoutDirection = .leftToRight }
        scrollView.contentView = clipView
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
        track.onPress = { [weak self] in
            self?.isHoldingTrack = true
            self?.onHold?()
        }
        track.onDrag = { [weak self] in self?.drag(toScrollX: $0) }
        track.onRelease = { [weak self] in
            self?.isHoldingTrack = false
            self?.onRest?()
        }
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
        NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isLiveScrolling = true
                self?.onHold?()
                if self?.activeScroll == nil { self?.liveScrollOrigin = self?.playheadOffset }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isLiveScrolling = false
                self?.activeScroll = nil
                self?.settleOutOfPause(scrolledFrom: self?.liveScrollOrigin)
                self?.onRest?()
            }
        }
        // The scroll view's delegate is asked where momentum should end. The property is
        // not public; without it, a scroll that stops in a pause still settles afterwards.
        let setDelegate = NSSelectorFromString("setDelegate:")
        if scrollView.responds(to: setDelegate) { scrollView.perform(setDelegate, with: self) }
        updateGeometry()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // To VoiceOver the timeline is one control that is adjusted, as a slider: its value is
    // what its owner says of the moment shown (`setAccessibilityValue`), and a step moves it
    // as an arrow key does. The buttons across pauses stay its own.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityPerformIncrement() -> Bool {
        onAccessibilityStep?(true)
        return onAccessibilityStep != nil
    }
    override func accessibilityPerformDecrement() -> Bool {
        onAccessibilityStep?(false)
        return onAccessibilityStep != nil
    }

    // Geometry follows the view's size. (`layout` names the timeline layout here, so the
    // size is tracked where it is set instead of in the layout pass.)
    override func setFrameSize(_ newSize: NSSize) {
        // Growing the viewport can clamp the old document before it grows.
        // Preserve the position from before AppKit resizes the scroll view.
        guard newSize != frame.size else { return super.setFrameSize(newSize) }
        updateGeometry(at: playheadOffset) {
            super.setFrameSize(newSize)
            track.leadingInset = bounds.width / 2
        }
    }

    private func updateGeometry() {
        // Half the visible width of empty track at each end lets both ends reach the playhead.
        if track.leadingInset != bounds.width / 2 || extent.frame.height != bounds.height {
            updateGeometry(at: playheadOffset) { track.leadingInset = bounds.width / 2 }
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
        // Fingers that come down while the momentum of the last swipe is still running
        // begin a new scroll, which the scroll view does not announce as one.
        if event.phase == .began { liveScrollOrigin = playheadOffset }
        let scroll = horizontal(event)
        if event.phase == .began || event.momentumPhase == .began { activeScroll = scroll }
        scrollView.scrollWheel(with: scroll)
    }

    /// A scroll that finishes before the first display refresh would lose all its
    /// movement if its beginning and end were replayed together. Apply the movement
    /// already made as one clip position. An unfinished swipe gives AppKit its
    /// beginning without applying that movement a second time.
    func applyOpeningScrolls(_ events: [NSEvent]) {
        guard !events.isEmpty else { return }
        let clip = scrollView.contentView
        var x = clip.bounds.minX
        let maximum = max(track.contentWidth - bounds.width, 0)
        var origin = playheadOffset
        var phases: [NSEvent] = []
        for event in events {
            let scroll = horizontal(event)
            if event.phase == .began {
                phases.removeAll()
                origin = TimeInterval(x / pointsPerSecond)
            }
            if !event.phase.isEmpty && event.phase != .changed || !event.momentumPhase.isEmpty && event.momentumPhase != .changed {
                phases.append(scroll)
            }
            let unit = scroll.hasPreciseScrollingDeltas ? 1 : scrollView.horizontalLineScroll
            x = min(max(x - scroll.scrollingDeltaX * unit, 0), maximum)
        }
        clip.scroll(to: NSPoint(x: x, y: 0))
        scrollView.reflectScrolledClipView(clip)
        // AppKit owns the transition from fingers to momentum, including the wait
        // after the fingers lift to learn whether momentum follows.
        liveScrollOrigin = origin
        if phases.isEmpty { settleOutOfPause(scrolledFrom: origin) }
        for phase in phases {
            if phase.phase == .began || phase.momentumPhase == .began { activeScroll = phase }
            sendPhase(phase)
        }
    }

    /// Closing takes the remaining events away from the strip. End AppKit's
    /// tracking as well, or the next opening still has a live scroll.
    func cancelScroll() {
        guard let event = activeScroll else { return }
        activeScroll = nil
        sendPhase(event, cancelling: true)
    }

    private func sendPhase(_ event: NSEvent, cancelling: Bool = false) {
        guard let copy = event.cgEvent?.copy() else { return }
        for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                    .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2,
                                    .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2] {
            copy.setIntegerValueField(field, value: 0)
        }
        if cancelling {
            copy.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.cancelled.rawValue))
            copy.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        }
        if let phase = NSEvent(cgEvent: copy) { scrollView.scrollWheel(with: phase) }
    }

    private func horizontal(_ event: NSEvent) -> NSEvent {
        let discrete = event.phase.isEmpty && event.momentumPhase.isEmpty
        if event.phase == .began || event.phase == .mayBegin || discrete {
            isVerticalSwipe = nil
            initialMovement = .zero
        }
        if let isVerticalSwipe { return isVerticalSwipe ? Self.turnHorizontal(event) : event }
        // A single point across the swipe as the fingers touch down must not
        // decide its axis. Use the same movement as a drag on the track.
        initialMovement.x += event.scrollingDeltaX
        initialMovement.y += event.scrollingDeltaY
        let vertical = abs(initialMovement.y) > abs(initialMovement.x)
        if max(abs(initialMovement.x), abs(initialMovement.y)) >= TimelineTrackView.dragThreshold {
            isVerticalSwipe = vertical
        }
        return vertical ? Self.turnHorizontal(event) : event
    }

    /// Scrolls the timeline by a distance, for the arrow keys. A step that lands in a
    /// pause in recording lands at its far side instead. The new position is reported
    /// like the user's own scrolling.
    func scroll(byPoints points: CGFloat) {
        let clipView = scrollView.contentView
        let maximumX = max(track.contentWidth - bounds.width, 0)
        // A key press is a step, not a movement: it lands across a pause without a glide.
        isStepping = true
        defer { isStepping = false }
        clipView.scroll(to: NSPoint(x: min(max(clipView.bounds.minX + points, 0), maximumX), y: 0))
        scrollView.reflectScrolledClipView(clipView)
    }

    /// Runs a change to the track's geometry and places the playhead afterwards.
    private func updateGeometry(at offset: TimeInterval, as move: TimelineTrackView.Move = .continuous, _ change: () -> Void) {
        // Resizing the content makes the scroll view adjust its position, which must not
        // be taken for the user scrolling: the position means another moment until it is
        // restored below.
        isScrollingProgrammatically = true
        change()
        extent.setFrameSize(NSSize(width: track.contentWidth, height: bounds.height))
        place(at: offset, as: move)
        placeGapButtons()
    }

    /// Goes to an offset with a glide, and reports it like a scroll by the user.
    ///
    /// The scroll position moves at once, so the moment shown, its frame and its tall tick
    /// are the ones arrived at from the first moment. Only the drawing of the timeline
    /// travels the distance, with the tall tick in it, as one piece.
    func skip(to offset: TimeInterval) {
        glide(to: offset)
        onScroll?(playheadOffset, .jump)
    }

    /// Move the strip alone when the caller already has the exact frame to show.
    func glide(to offset: TimeInterval) {
        // Without a window on screen there is no display to pace a glide, and with Reduce
        // Motion there is no glide: the drawing is there at once.
        let glides = window?.isVisible == true && !motion.reducesMotion()
        place(at: min(max(offset, 0), layout.duration), as: glides ? .jumpLeavingDrawing : .jump)
        if glides { startGlide() }
    }

    /// Lets the drawing catch up with a scroll position that has just jumped, from where
    /// it is drawn now: a glide that interrupts another carries on from it.
    private func startGlide() {
        glide = TimelineGlide(distance: track.displayShift)
        if glideLink == nil {
            let link = displayLink(target: self, selector: #selector(advanceGlide(_:)))
            link.add(to: .main, forMode: .common)
            glideLink = link
        }
    }

    @objc private func advanceGlide(_ link: CADisplayLink) {
        advanceGlide(frameAt: link.timestamp, shownAt: link.targetTimestamp)
    }

    /// Moves the drawing to where the glide is when the frame being made is shown.
    private func advanceGlide(frameAt: CFTimeInterval, shownAt: CFTimeInterval) {
        guard var glide else { return }
        track.setDisplayShift(glide.shift(frameAt: frameAt, shownAt: shownAt))
        placeGapButtons()
        self.glide = glide
        if glide.isOver(shownAt: shownAt) {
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
            track.scroll(to: scrollView.contentView.bounds.minX, placement)
            previousOffset = playheadOffset
            placeGapButtons()
        }
        // AppKit's own move to a whole pixel, less than a pixel from where the timeline was
        // placed, is nobody's movement: the moment shown stays where it was placed.
        guard !isScrollingProgrammatically, !clipView.isTakingLayer else { return }
        if isStepping {
            let destination = layout.skippingGaps(from: previousOffset, to: playheadOffset)
            if destination != playheadOffset { playheadOffset = destination }
        }
        onScroll?(playheadOffset, isStepping ? .jump : .continuous)
    }

    /// Where the momentum of a swipe should end, asked by the scroll view when the
    /// momentum begins. An end inside a pause in recording is moved to an edge of the
    /// pause, and the scroll view shapes the momentum to arrive there.
    ///
    /// This is the scroll view's own delegate method, which AppKit does not declare
    /// publicly. It has the meaning of `scrollViewWillEndDragging(_:withVelocity:targetContentOffset:)`
    /// in UIKit.
    @objc(scrollViewBeganMomentum:withVelocity:targetContentOffset:)
    func scrollViewBeganMomentum(
        _ scrollView: NSScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let offset = TimeInterval(targetContentOffset.pointee.x / track.pointsPerSecond)
        guard let resting = restingOffset(for: offset, scrolledFrom: liveScrollOrigin) else { return }
        targetContentOffset.pointee.x = CGFloat(resting) * track.pointsPerSecond
    }

    /// Where a scroll that would stop at `offset` rests instead, if `offset` is inside a
    /// pause in recording. A scroll that came into the pause from outside rests at the
    /// nearer edge. One that began in the pause, at an edge or between the two, rests at
    /// the edge it is heading for.
    private func restingOffset(for offset: TimeInterval, scrolledFrom origin: TimeInterval?) -> TimeInterval? {
        // Past either end the scroll view bounces back by itself.
        guard offset > 0, offset < layout.duration, let gap = layout.gap(containing: offset) else { return nil }
        // Scroll positions are whole points.
        let tolerance = TimeInterval(1 / track.pointsPerSecond)
        if let origin, origin >= gap.lowerBound - tolerance, origin <= gap.upperBound + tolerance, abs(offset - origin) > tolerance {
            return offset > origin ? gap.upperBound : gap.lowerBound
        }
        return layout.nearestRecordedOffset(to: offset)
    }

    /// Glides out of a pause in recording that the timeline has stopped in.
    /// - Parameter origin: Where the scroll that stopped there began. Without one, as
    ///   after zooming, the timeline goes to the nearer edge.
    func settleOutOfPause(scrolledFrom origin: TimeInterval? = nil) {
        guard !isDragging, let resting = restingOffset(for: playheadOffset, scrolledFrom: origin) else { return }
        skip(to: resting)
    }

    /// The same event with its vertical movement turned into horizontal movement when
    /// the gesture is mostly vertical, so swiping up or down scrubs the timeline too.
    static func turnHorizontal(_ event: NSEvent) -> NSEvent {
        guard let copy = event.cgEvent?.copy() else { return event }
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
    // The scroll view scrolls on the main thread, where it asks its delegate where
    // momentum should end.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }
}
