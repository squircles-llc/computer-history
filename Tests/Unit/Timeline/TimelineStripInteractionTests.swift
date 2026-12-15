import AppKit
import Testing
@testable import App

/// The timeline must move like any native scrolling content: by the pointer's exact
/// travel when dragged, and by what a plain scroll view moves when scrolled.
@Suite @MainActor struct TimelineStripInteractionTests {
    private let pointsPerSecond: CGFloat = 6

    /// A strip showing an hour of one app, in a window that is never shown.
    private func makeStrip() -> (TimelineStripView, NSWindow) {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let segment = frontWindow(
            id: 1, bundleID: "com.apple.finder", appName: "Finder", windowTitle: nil, url: nil, displayID: 1,
            startDate: start, endDate: start.addingTimeInterval(3600)
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 900, height: 44), motion: .test)
        strip.place(in: window)
        strip.layout = TimelineLayout(windows: [segment], now: start.addingTimeInterval(3600))
        strip.pointsPerSecond = pointsPerSecond
        strip.playheadOffset = 1800
        return (strip, window)
    }

    private func mouseEvent(_ type: NSEvent.EventType, x: CGFloat, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 22), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    @Test func aWiderViewportPreservesTheFirstSwipeNearNow() {
        let (strip, window) = makeStrip()
        defer { window.close() }
        strip.playheadOffset = strip.layout.duration - 2
        var reported: [TimeInterval] = []
        strip.onScroll = { offset, _ in reported.append(offset) }
        strip.setFrameSize(NSSize(width: 1400, height: 44))
        #expect(strip.playheadOffset == strip.layout.duration - 2)
        #expect(reported.isEmpty)
    }

    @Test func draggingMovesTheTimelineByExactlyThePointerDistance() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        var reported: [TimeInterval] = []
        strip.onScroll = { offset, _ in reported.append(offset) }

        track.mouseDown(with: try mouseEvent(.leftMouseDown, x: 400, in: window))
        for x in [410.0, 437.5, 520.0] {
            track.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: x, in: window))
            // The moment that was under the pointer at the press is still under it.
            #expect(abs(strip.playheadOffset - (1800 - (x - 400) / pointsPerSecond)) < 0.0001)
        }
        track.mouseUp(with: try mouseEvent(.leftMouseUp, x: 520, in: window))
        #expect(reported.count == 3)
    }

    /// A press released in place is a click, not a drag: the timeline goes to the moment
    /// clicked, at once as far as the frame shown is concerned. (In a window not on screen
    /// nothing glides, so the drawing is there at once too; the glide is in the UI tests.)
    @Test func aClickGoesToTheMoment() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        var reported: [TimeInterval] = []
        strip.onScroll = { offset, _ in reported.append(offset) }
        track.mouseDown(with: try mouseEvent(.leftMouseDown, x: 300, in: window))
        track.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 301, in: window))
        track.mouseUp(with: try mouseEvent(.leftMouseUp, x: 301, in: window))
        // 149 points left of the playhead, at 6 points per second.
        let clicked = 1800 - 149 / pointsPerSecond
        #expect(abs(strip.playheadOffset - clicked) < 0.0001)
        #expect(reported.count == 1 && abs(reported[0] - clicked) < 0.0001)
        #expect(abs(track.offset(atX: 450) - clicked) * pointsPerSecond < 0.001)
    }

    @Test func followingASoundWritesOnlyTheScrollPositionByAnyPartOfAPoint() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        var calls = 0
        strip.onScroll = { _, _ in calls += 1 }
        strip.onHold = { calls += 1 }
        strip.onRest = { calls += 1 }
        let clip = strip.scrollView.contentView
        // A refresh of a display at 120 Hz is 1/120 s on: a twentieth of a point here.
        for step in 1...240 {
            let offset = 1800 + TimeInterval(step) / 120
            strip.follow(offset)
            // The position is the offset at the scale, not the nearest point or pixel.
            #expect(clip.bounds.minX == CGFloat(offset) * pointsPerSecond)
            #expect(track.scrollX == clip.bounds.minX)
            #expect(strip.playheadOffset == TimeInterval(clip.bounds.minX / pointsPerSecond))
        }
        // It is not a movement by the user: nothing is told of it.
        #expect(calls == 0)
        #expect(track.displayShift == 0)
    }

    /// At the first display of its window the scroll view's clip view is given its layer, and
    /// AppKit moves its bounds to a whole pixel then. That is not a movement by the user.
    @Test func theWindowsFirstDisplayIsNotAMovementByTheUser() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        window.contentView?.wantsLayer = true
        var calls = 0
        strip.onScroll = { _, _ in calls += 1 }
        // A third of a pixel past one, at two pixels a point.
        strip.follow(1800 + 1 / (6 * pointsPerSecond))
        #expect(strip.scrollView.contentView.layer == nil)
        window.displayIfNeeded()
        #expect(strip.scrollView.contentView.layer != nil)
        #expect(calls == 0)
    }

    /// What the track shows is laid out once. A move within it changes one translation of
    /// its layers: no view gets another frame, and nothing is asked to draw.
    @Test func aMoveWithinWhatIsLaidOutOnlyTranslatesItsLayers() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        track.layoutContentIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
        let content = try #require(track.subviews.first)
        let barView = try #require(content.descendants(ofType: TimelineBarGlass.self).first)
        let contentFrame = content.frame, barFrame = barView.frame, bars = barView.bars
        let shift = { content.layer?.sublayerTransform.m41 }
        let before = track.scrollX
        for step in 1...120 {
            strip.follow(1800 + TimeInterval(step) / 120)
            #expect(shift() == before - track.scrollX)
        }
        #expect(track.scrollX - before == pointsPerSecond)
        #expect(content.frame == contentFrame && barView.frame == barFrame && barView.bars == bars)
        // The scroll view asks the strip to display at each scroll; the track's own move does not.
        window.contentView?.displayIfNeeded()
        #expect(shift() == -pointsPerSecond)
        track.scroll(to: track.scrollX + 0.25, .continuous)
        #expect(shift() == -pointsPerSecond - 0.25)
        #expect(!track.needsDisplay && !content.needsDisplay && !barView.needsDisplay && !barView.needsLayout)
    }

    /// Every session has a bar in its app's tint, and no bar is a glass view or a view at
    /// all: a view for each bar is laid out at every change.
    @Test func theBarsAreDrawnByOneViewAndNoneIsAView() throws {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let apps = ["com.apple.finder", "com.apple.Safari", "com.apple.mail"]
        let windows: [FrontWindowRecord] = (0..<30).map { (index: Int) -> FrontWindowRecord in
            let begin = start.addingTimeInterval(TimeInterval(index * 120))
            return frontWindow(
                id: Int64(index + 1), bundleID: apps[index % 3], appName: "App", windowTitle: nil, url: nil, displayID: 1,
                startDate: begin, endDate: begin.addingTimeInterval(120)
            )
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 900, height: 44), motion: .test)
        strip.place(in: window)
        strip.layout = TimelineLayout(windows: windows, now: start.addingTimeInterval(3600))
        strip.pointsPerSecond = 0.2
        strip.playheadOffset = 1800
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        track.layoutContentIfNeeded()
        let content = try #require(track.subviews.first)
        let barView = try #require(content.descendants(ofType: TimelineBarGlass.self).first)
        #expect(barView.bars.count == 30)
        #expect(Set(barView.bars.map(\.tint)) == Set(apps.map { AppCatalog.shared.color(for: $0) }))
        #expect(Set(barView.bars.map(\.id)).count == 30)
        #expect(content.descendants(ofType: NSGlassEffectView.self).first == nil)
    }

    /// A window seen at a single moment has a bar, without adding time to its recording.
    @Test func aSingleRecordedMomentHasABarAtItsTime() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let recording = frontWindow(
            id: 1, bundleID: "com.apple.finder", appName: "Finder", windowTitle: nil, url: nil, displayID: 1,
            startDate: start, endDate: start
        )
        strip.layout = TimelineLayout(windows: [recording], now: start + 3600)
        strip.playheadOffset = 0
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        track.layoutContentIfNeeded()
        let glass = try #require(track.descendants(ofType: TimelineBarGlass.self).first)
        #expect(strip.layout.gaps == [0...3600])
        #expect(glass.bars.count == 1)
        #expect(glass.bars.first?.width == 2)
    }

    /// When the view comes to the end of what is laid out, the track lays it out again
    /// around the new position, at the next display.
    @Test func atTheEndOfWhatIsLaidOutTheTrackLaysItOutAgain() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        track.layoutContentIfNeeded()
        window.contentView?.displayIfNeeded()
        let content = try #require(track.subviews.first)
        // A quarter of the view lies laid out on either side: 225 points, 37.5 s here.
        strip.follow(1800 + 37)
        window.contentView?.displayIfNeeded()
        #expect(content.layer?.sublayerTransform.m41 == -37 * pointsPerSecond)
        strip.follow(1800 + 38)
        window.contentView?.displayIfNeeded()
        #expect(content.layer?.sublayerTransform.m41 == 0)
        // The bar of the one session still covers the view.
        let barView = try #require(content.descendants(ofType: TimelineBarGlass.self).first)
        let bar = try #require(barView.bars.first)
        let minX = content.frame.minX + bar.minX, maxX = content.frame.minX + bar.minX + bar.width
        #expect(minX <= 0 && maxX >= track.bounds.width)
    }

    @Test func thePressAndTheGestureAreToldBeforeTheTimelineMovesAndTheirEndAfter() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        var events: [String] = []
        strip.onHold = { events.append("hold") }
        strip.onScroll = { _, movement in events.append(movement == .jump ? "jump" : "scroll") }
        strip.onRest = { events.append("rest") }
        // A click.
        track.mouseDown(with: try mouseEvent(.leftMouseDown, x: 300, in: window))
        #expect(events == ["hold"])
        #expect(strip.announcesRest)
        track.mouseUp(with: try mouseEvent(.leftMouseUp, x: 300, in: window))
        #expect(events == ["hold", "jump", "rest"])
        #expect(!strip.announcesRest)
        // A drag.
        events = []
        track.mouseDown(with: try mouseEvent(.leftMouseDown, x: 400, in: window))
        track.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 380, in: window))
        track.mouseUp(with: try mouseEvent(.leftMouseUp, x: 380, in: window))
        #expect(events == ["hold", "scroll", "rest"])
        // A gesture on the scroll view, which says when it begins and when it has ended.
        events = []
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: strip.scrollView)
        #expect(events == ["hold"])
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: strip.scrollView)
        #expect(events == ["hold", "rest"])
    }

    /// The drawing glides from where it was to the scroll position: at first it is all the
    /// distance away, so what was under the pointer stays there; it closes in fast and
    /// settles, and is there when the glide's time is up.
    @Test func theGlideStartsWhereTheDrawingWasAndSettles() {
        let duration = TimelineGlide.duration
        #expect(TimelineGlide.shift(of: 149, after: 0) == 149)
        #expect(TimelineGlide.shift(of: 149, after: duration) == 0)
        #expect(TimelineGlide.shift(of: -80, after: duration * 2) == 0)
        let steps = (0...20).map { TimelineGlide.shift(of: 149, after: duration * Double($0) / 20) }
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 > $1 || $1 == 0 })
        // Fast at first: in the first fifth of the time, more of the way than at an even pace.
        #expect(TimelineGlide.shift(of: 149, after: duration / 5) < 149 * 4 / 5)
    }

    /// The glide's time starts at its first frame, however late the work of the jump lets
    /// that come, and each frame is placed for when it is shown. A frame that comes late
    /// in the glide finds it as far on as the time it is shown.
    @Test func theGlideStartsAtItsFirstFrame() {
        var glide = TimelineGlide(distance: 600)
        let frame = 1.0 / 60
        func near(_ shift: CGFloat, after elapsed: TimeInterval) -> Bool { abs(shift - TimelineGlide.shift(of: 600, after: elapsed)) < 0.000_001 }
        // The first frame comes 0.1 s after the jump, and shows one frame of the way.
        #expect(near(glide.shift(frameAt: 10.1, shownAt: 10.1 + frame), after: frame))
        #expect(!glide.isOver(shownAt: 10.1 + frame))
        #expect(near(glide.shift(frameAt: 10.1 + frame, shownAt: 10.1 + 2 * frame), after: 2 * frame))
        // After frames that did not come, the one that does is where the time says.
        #expect(near(glide.shift(frameAt: 10.25, shownAt: 10.25 + frame), after: 0.15 + frame))
        #expect(glide.shift(frameAt: 10.4, shownAt: 10.4 + frame) == 0)
        #expect(glide.isOver(shownAt: 10.4 + frame))
    }

    /// The timeline moves like a plain scroll view because it is one: scroll events are
    /// handed to a standard `NSScrollView`, whose position is the playhead offset.
    @Test func scrollingIsDoneByAStandardScrollView() {
        let (strip, window) = makeStrip()
        defer { window.close() }
        // Its class adds the views that lie over it and changes nothing of how it scrolls.
        let scrollWheel = #selector(NSScrollView.scrollWheel(with:))
        #expect(type(of: strip.scrollView).instanceMethod(for: scrollWheel) == NSScrollView.instanceMethod(for: scrollWheel))
        // Its content is as long as the timeline: an hour, plus half the width at each end.
        #expect(strip.scrollView.documentView?.frame.width == 3600 * pointsPerSecond + 900)
        // The scroll position and the playhead offset are the same thing.
        strip.scrollView.contentView.scroll(to: NSPoint(x: 600 * pointsPerSecond, y: 0))
        #expect(strip.playheadOffset == 600)
    }

    /// A strip with two recordings an hour apart: 0–100 s and 3700–3800 s.
    private func makeStripWithGap() -> (TimelineStripView, NSWindow) {
        let (strip, window) = makeStrip()
        let start = Date(timeIntervalSinceReferenceDate: 0)
        func recording(_ id: Int64, from: TimeInterval, to: TimeInterval) -> FrontWindowRecord {
            frontWindow(
                id: id, bundleID: "com.apple.finder", appName: "Finder", windowTitle: nil, url: nil, displayID: 1,
                startDate: start.addingTimeInterval(from), endDate: start.addingTimeInterval(to)
            )
        }
        strip.layout = TimelineLayout(
            windows: [recording(1, from: 0, to: 100), recording(2, from: 3700, to: 3800)], now: start.addingTimeInterval(3800)
        )
        return (strip, window)
    }

    /// A jump across a pause of 3 h 17 min, zoomed out so that it is 556 points long, more
    /// than the quarter of the view laid out on either side. The scroll position is at the
    /// far edge at once, and the drawing glides there, frame by frame as at 60 Hz, as one
    /// piece: the way is laid out before the first frame and nothing is laid out again on
    /// it, the content only translates, and the one tick that stands tall is the playhead tick of
    /// the moment arrived at, which glides in with the scale under it. No tick on the way
    /// is raised, and the playhead tick is in the middle when the glide is over.
    @Test func aGlideMovesTheTimelineAsOnePieceWithTheMarkOfTheMomentArrivedAt() throws {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let pointsPerSecond: CGFloat = 0.047
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2045, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 2045, height: 44), motion: .test)
        strip.place(in: window)
        func recording(_ id: Int64, from: TimeInterval, to: TimeInterval) -> FrontWindowRecord {
            frontWindow(
                id: id, bundleID: "com.apple.finder", appName: "Finder", windowTitle: nil, url: nil, displayID: 1,
                startDate: start.addingTimeInterval(from), endDate: start.addingTimeInterval(to)
            )
        }
        let pause = 3600.0...15422.0
        strip.layout = TimelineLayout(windows: [recording(1, from: 0, to: pause.lowerBound), recording(2, from: pause.upperBound, to: 19022)], now: start.addingTimeInterval(19022))
        strip.pointsPerSecond = pointsPerSecond
        strip.playheadOffset = pause.lowerBound
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        window.contentView?.displayIfNeeded()
        track.layoutContentIfNeeded()
        let scale = TimelineScale(pointsPerSecond: Double(pointsPerSecond))
        let tick = try #require(scale.momentTick(for: start.addingTimeInterval(pause.upperBound)))
        let tickOffset = tick.timeIntervalSince(start)

        // The jump, as `skip(to:)` makes it in a window on screen, and the display after it.
        track.scroll(to: CGFloat(pause.upperBound) * pointsPerSecond, .jumpLeavingDrawing)
        let distance = track.displayShift
        #expect(abs(distance + CGFloat(pause.upperBound - pause.lowerBound) * pointsPerSecond) < 0.001)
        window.contentView?.displayIfNeeded()
        track.layoutContentIfNeeded()
        let content = try #require(track.subviews.first)
        let raisedView = content.subviews[1]
        let laidOut = (content: content.frame, raised: raisedView.frame)
        let translation = { (content.layer?.sublayerTransform.m41 ?? .nan) + track.displayShift }
        let rest = translation()
        for frame in 0...20 {
            track.setDisplayShift(TimelineGlide.shift(of: distance, after: Double(frame) / 60))
            window.contentView?.displayIfNeeded()
            track.layoutContentIfNeeded()
            #expect(content.frame == laidOut.content && raisedView.frame == laidOut.raised, "laid out again at frame \(frame)")
            #expect(abs(translation() - rest) < 0.001, "not one translation at frame \(frame)")
            let raised = track.raisedTicks(at: CACurrentMediaTime())
            #expect(raised.map(\.tick.date) == [tick] && raised.allSatisfy(\.isPlayheadTick), "raised at frame \(frame): \(raised.map { $0.tick.date.timeIntervalSince(start) })")
            let tickX = track.bounds.midX + CGFloat(tickOffset - pause.upperBound) * pointsPerSecond - track.displayShift
            #expect(abs(track.offset(atX: tickX) - tickOffset) * pointsPerSecond < 0.001)
        }
        #expect(track.displayShift == 0)
        #expect(abs(track.offset(atX: track.bounds.midX) - tickOffset) <= (scale.momentTickStep ?? 0) / 2)
    }

    /// A scroll beyond the stretch laid out has the content laid out again. The tick left is
    /// raised as after any other step, and settles: without the display link it stayed as tall
    /// as the playhead tick beside it until the next scroll.
    @Test func aTickLeftByAScrollThatLaysTheContentOutAgainSettles() throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        strip.playheadOffset = 3720
        window.contentView?.displayIfNeeded()
        track.layoutContentIfNeeded()
        #expect(track.wakeLink == nil)
        let content = try #require(track.subviews.first)
        let arrival = track.offset(atX: track.bounds.midX) * TimeInterval(strip.pointsPerSecond) + Double(content.frame.width)
        track.scroll(to: CGFloat(arrival), .continuous)
        track.layoutContentIfNeeded()
        #expect(track.wakeLink != nil)
        let settled = track.raisedTicks(at: CACurrentMediaTime() + TimelineTickWake.duration)
        #expect(settled.map(\.isPlayheadTick) == [true])
    }

    /// A click in a pause goes to the nearest recording: the end of the one before or the
    /// start of the one after, whichever is closer to the click.
    @Test func aClickInAPauseGoesToTheNearestRecording() throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        // Zoomed out so the whole pause (100 s to 3700 s) is in view, the playhead at its end.
        strip.pointsPerSecond = 0.1
        strip.playheadOffset = 3700
        func click(atOffset offset: TimeInterval) throws {
            let x = track.bounds.midX + CGFloat(offset - strip.playheadOffset) * strip.pointsPerSecond
            track.mouseDown(with: try mouseEvent(.leftMouseDown, x: x, in: window))
            track.mouseUp(with: try mouseEvent(.leftMouseUp, x: x, in: window))
        }
        try click(atOffset: 2500)
        #expect(strip.playheadOffset == 3700)
        // At this zoom a pixel is five seconds, which is as exactly as a position can be held.
        try click(atOffset: 500)
        #expect(abs(strip.playheadOffset - 100) <= 5)
        // A click on a recording goes to the moment clicked.
        try click(atOffset: 40)
        #expect(abs(strip.playheadOffset - 40) <= 5)
    }

    /// A pause scrolls by like anything else: nothing on the timeline changes how far a
    /// scroll moves it.
    @Test func scrollingMovesThroughPauses() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        var reported: [TimeInterval] = []
        strip.onScroll = { offset, _ in reported.append(offset) }
        strip.playheadOffset = 3720
        strip.scrollView.contentView.scroll(to: NSPoint(x: 3680 * pointsPerSecond, y: 0))
        #expect(strip.playheadOffset == 3680)
        strip.scrollView.contentView.scroll(to: NSPoint(x: 2000 * pointsPerSecond, y: 0))
        #expect(strip.playheadOffset == 2000)
        #expect(reported == [3680, 2000])
    }

    /// The scroll view asks the strip where a swipe's momentum should end. An end inside
    /// a pause (100 s to 3700 s) is moved to the nearer edge; any other is left alone.
    @Test func momentumThatWouldEndInAPauseEndsAtItsNearerEdge() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        #expect(strip.scrollView.value(forKey: "delegate") as? TimelineStripView === strip)
        #expect(momentumEnd(of: strip, from: 60, proposed: 500) == 100)
        #expect(momentumEnd(of: strip, from: 60, proposed: 3000) == 3700)
        #expect(momentumEnd(of: strip, from: 3750, proposed: 3000) == 3700)
        #expect(momentumEnd(of: strip, from: 3750, proposed: 500) == 100)
        #expect(momentumEnd(of: strip, from: 60, proposed: 90) == 90)
        #expect(momentumEnd(of: strip, from: 60, proposed: 3750) == 3750)
        // Past the ends the scroll view bounces back by itself.
        #expect(momentumEnd(of: strip, from: 60, proposed: -20) == -20)
        #expect(momentumEnd(of: strip, from: 3750, proposed: 3900) == 3900)
    }

    /// A swipe that begins at an edge of a pause and goes into it crosses the pause,
    /// however little momentum it has.
    @Test func aSwipeFromTheEdgeOfAPauseCrossesIt() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        #expect(momentumEnd(of: strip, from: 100, proposed: 130) == 3700)
        #expect(momentumEnd(of: strip, from: 3700, proposed: 3650) == 100)
        // Away from the pause it is a swipe like any other.
        #expect(momentumEnd(of: strip, from: 100, proposed: 40) == 40)
        #expect(momentumEnd(of: strip, from: 3700, proposed: 3760) == 3760)
        // A swipe that begins a little before the edge stops at it.
        #expect(momentumEnd(of: strip, from: 95, proposed: 130) == 100)
    }

    /// A swipe that begins inside a pause, as one that turns back partway across, ends
    /// at the edge it heads for, even when the other edge is nearer.
    @Test func aSwipeThatBeginsInAPauseEndsAtTheEdgeItHeadsFor() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        #expect(momentumEnd(of: strip, from: 500, proposed: 700) == 3700)
        #expect(momentumEnd(of: strip, from: 3000, proposed: 2800) == 100)
        #expect(momentumEnd(of: strip, from: 500, proposed: 50) == 50)
    }

    /// Zooming can leave the playhead in a pause; asked to settle, the timeline goes to
    /// the nearer edge.
    @Test func settlingWithoutAScrollGoesToTheNearerEdge() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        strip.playheadOffset = 3000
        strip.settleOutOfPause()
        #expect(strip.playheadOffset == 3700)
        strip.playheadOffset = 50
        strip.settleOutOfPause()
        #expect(strip.playheadOffset == 50)
    }

    /// Where the strip has a swipe's momentum end, for a swipe that begins at one offset
    /// and would carry to another.
    private func momentumEnd(of strip: TimelineStripView, from origin: TimeInterval, proposed offset: TimeInterval) -> TimeInterval {
        strip.playheadOffset = origin
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: strip.scrollView)
        var target = CGPoint(x: offset * pointsPerSecond, y: 0)
        strip.scrollViewBeganMomentum(strip.scrollView, withVelocity: .zero, targetContentOffset: &target)
        return target.x / pointsPerSecond
    }

    /// A scroll without momentum can stop in a pause. When it has ended, the timeline goes
    /// to an edge of the pause by the same rule as momentum.
    @Test func aScrollThatStopsInAPauseSettlesAtAnEdge() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        // In an unshown window nothing glides, so positions are final at once.
        func stop(at offset: TimeInterval, from origin: TimeInterval) -> TimeInterval {
            strip.playheadOffset = origin
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: strip.scrollView)
            strip.scrollView.contentView.scroll(to: NSPoint(x: offset * pointsPerSecond, y: 0))
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: strip.scrollView)
            return strip.playheadOffset
        }
        #expect(stop(at: 300, from: 60) == 100)
        #expect(stop(at: 3000, from: 60) == 3700)
        #expect(stop(at: 130, from: 100) == 3700)
        #expect(stop(at: 3650, from: 3700) == 100)
        #expect(stop(at: 50, from: 60) == 50)
    }

    /// A pause belongs to the same continuous track as the recordings on either side.
    /// Even just inside each edge, a press can start a drag or select the nearer recording.
    @Test func bothEdgesOfAPauseBelongToTheTrack() throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        let gap = try #require(strip.layout.gaps.first)
        #expect(strip.accessibilityRole() == .slider)
        var steps: [Bool] = []
        strip.onAccessibilityStep = { steps.append($0) }
        #expect(strip.accessibilityPerformIncrement())
        #expect(strip.accessibilityPerformDecrement())
        #expect(steps == [true, false])

        for scale in [pointsPerSecond, 0.1] {
            strip.pointsPerSecond = scale
            for edge in [gap.lowerBound, gap.upperBound] {
                strip.playheadOffset = edge
                let x = strip.bounds.midX + (edge == gap.lowerBound ? 15 : -15)
                #expect(strip.hitTest(NSPoint(x: x, y: strip.bounds.midY)) === track)
                #expect(!strip.subviews.contains { $0 is NSButton })
                let offset = track.offset(atX: x)
                #expect(gap.contains(offset))
                track.onSelectOffset?(offset)
                #expect(abs(strip.playheadOffset - edge) * scale < 1)
            }
        }
    }

    /// The arrow keys' movement: a distance on screen, which crosses a pause it would land
    /// in and stops at the ends.
    @Test func scrollingByADistanceMovesThatFarAndSkipsPauses() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        var reported: [TimeInterval] = []
        strip.onScroll = { offset, _ in reported.append(offset) }
        strip.playheadOffset = 3720
        strip.scroll(byPoints: -24)
        #expect(strip.playheadOffset == 3716)
        // 24 points further back would land in the pause; the movement crosses it.
        strip.playheadOffset = 3702
        strip.scroll(byPoints: -24)
        #expect(strip.playheadOffset == 100)
        // The timeline ends at 3800 s.
        strip.playheadOffset = 3799
        strip.scroll(byPoints: 24)
        #expect(strip.playheadOffset == 3800)
        #expect(reported == [3716, 100, 3800])
    }

    /// Dragging moves through a pause like through anything else.
    @Test func draggingDoesNotSkipPauses() throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        let track = try #require(strip.descendants(ofType: TimelineTrackView.self).first)
        strip.playheadOffset = 3720
        track.mouseDown(with: try mouseEvent(.leftMouseDown, x: 400, in: window))
        track.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 640, in: window))
        track.mouseUp(with: try mouseEvent(.leftMouseUp, x: 640, in: window))
        #expect(abs(strip.playheadOffset - 3680) < 0.0001)
    }

    /// A vertical swipe is handed on as the same swipe turned horizontal, delta for delta.
    @Test func verticalScrollingIsTurnedIntoTheSameHorizontalScrolling() throws {
        func scrollEvent(horizontal: Int32, vertical: Int32) throws -> NSEvent {
            let event = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0
            ))
            return try #require(NSEvent(cgEvent: event))
        }
        let vertical = try scrollEvent(horizontal: 0, vertical: 37)
        let converted = TimelineStripView.turnHorizontal(vertical)
        let native = try scrollEvent(horizontal: 37, vertical: 0)
        #expect(converted.scrollingDeltaX == native.scrollingDeltaX && converted.scrollingDeltaY == 0)
        #expect(converted.deltaX == native.deltaX && converted.deltaY == 0)
        #expect(converted.hasPreciseScrollingDeltas == native.hasPreciseScrollingDeltas)

    }

    @Test func cancellingASwipeEndsLiveScrolling() async throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        func wheel(_ x: Int32, _ y: Int32, phase: Int64) throws -> NSEvent {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            return try #require(NSEvent(cgEvent: event))
        }
        let start = strip.playheadOffset * pointsPerSecond
        strip.applyOpeningScrolls([try wheel(0, 1, phase: 1), try wheel(12, 0, phase: 2)])
        let travel = start - strip.playheadOffset * pointsPerSecond
        #expect(travel == 13)
        #expect(strip.announcesRest)
        strip.cancelScroll()
        let limit = ContinuousClock.now + .seconds(5)
        while strip.announcesRest, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!strip.announcesRest)
    }

    /// A slight vertical movement in the opposite direction as the fingers slow
    /// should not reverse the swipe. The next swipe may use the other axis.
    ///
    /// AppKit applies a gesture's movement to the scroll view only at the next refresh of
    /// a display, which never comes while the displays sleep. So the travel is what the
    /// strip moves itself plus what it hands the scroll view to move, which is where the
    /// strip decides the axis.
    @Test(arguments: [0, 1, 2]) func eachSwipeKeepsItsFirstAxis(eventsWhileOpening: Int) throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let scrollView = strip.scrollView
        try #require(object_getClass(scrollView) == TimelineScrollView.self)
        object_setClass(scrollView, ScrollTaker.self)
        func wheel(_ x: Int32, _ y: Int32, phase: Int64) throws -> NSEvent {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            return try #require(NSEvent(cgEvent: event))
        }
        for vertical in [false, true] {
            let start = strip.playheadOffset * pointsPerSecond
            ScrollTaker.taken[ObjectIdentifier(scrollView)] = []
            let first = try vertical ? wheel(-1, 12, phase: 1) : wheel(12, -1, phase: 1)
            let second = try vertical ? wheel(-5, 2, phase: 2) : wheel(2, -5, phase: 2)
            let end = try wheel(0, 0, phase: 4)
            if eventsWhileOpening == 2 {
                strip.applyOpeningScrolls([first, second, end])
            } else {
                if eventsWhileOpening == 1 {
                    strip.applyOpeningScrolls([first])
                } else {
                    strip.scroll(with: first)
                }
                strip.scroll(with: second)
                strip.scroll(with: end)
            }
            let taken = ScrollTaker.taken[ObjectIdentifier(scrollView)] ?? []
            #expect(taken.allSatisfy { $0.hasPreciseScrollingDeltas })
            let travel = start - strip.playheadOffset * pointsPerSecond + taken.reduce(0) { $0 + $1.scrollingDeltaX }
            #expect(abs(travel - 14) < 0.01, "Travel \(travel), vertical \(vertical)")
        }
    }
}

/// Takes the place of the strip's scroll view for a test: it keeps each scroll event the
/// strip hands it, in place of moving at the next refresh of a display.
private final class ScrollTaker: TimelineScrollView {
    static var taken: [ObjectIdentifier: [NSEvent]] = [:]

    override func scrollWheel(with event: NSEvent) {
        Self.taken[ObjectIdentifier(self), default: []].append(event)
    }
}
