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
        let segment = SegmentRecord(
            id: 1, bundleID: "com.apple.finder", appName: "Finder", windowTitle: nil, url: nil, displayID: 1,
            startDate: start, endDate: start.addingTimeInterval(3600)
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 900, height: 44))
        window.contentView?.addSubview(strip)
        strip.layout = TimelineLayout(segments: [segment], now: start.addingTimeInterval(3600))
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

    @Test func draggingMovesTheTimelineByExactlyThePointerDistance() throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        let track = try #require(strip.descendant(ofType: TimelineTrackView.self))
        var reported: [TimeInterval] = []
        strip.onScroll = { reported.append($0) }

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
    /// clicked, at once as far as the frame shown is concerned, and the drawing glides.
    @Test func aClickGoesToTheMomentAndTheDrawingGlidesThere() async throws {
        let (strip, window) = makeStrip()
        defer { window.close() }
        // The glide is driven by the display; this window is on screen but all but invisible.
        window.alphaValue = 0.02
        window.orderFrontRegardless()
        let track = try #require(strip.descendant(ofType: TimelineTrackView.self))
        var reported: [TimeInterval] = []
        strip.onScroll = { reported.append($0) }
        track.mouseDown(with: try mouseEvent(.leftMouseDown, x: 300, in: window))
        track.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 301, in: window))
        track.mouseUp(with: try mouseEvent(.leftMouseUp, x: 301, in: window))
        // 149 points left of the playhead, at 6 points per second.
        let clicked = 1800 - 149 / pointsPerSecond
        #expect(abs(strip.playheadOffset - clicked) < 0.0001)
        #expect(reported.count == 1 && abs(reported[0] - clicked) < 0.0001)
        // The drawing starts where it was, the clicked moment still under the pointer.
        #expect(abs(track.x(for: clicked) - 301) < 0.001)
        while track.displayShift != 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(abs(track.x(for: clicked) - 450) < 0.001)
    }

    /// The timeline moves like a plain scroll view because it is one: scroll events are
    /// handed to a standard `NSScrollView`, whose position is the playhead offset.
    @Test func scrollingIsDoneByAStandardScrollView() {
        let (strip, window) = makeStrip()
        defer { window.close() }
        #expect(type(of: strip.scrollView) == NSScrollView.self)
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
        func segment(_ id: Int64, from: TimeInterval, to: TimeInterval) -> SegmentRecord {
            SegmentRecord(
                id: id, bundleID: "com.apple.finder", appName: "Finder", windowTitle: nil, url: nil, displayID: 1,
                startDate: start.addingTimeInterval(from), endDate: start.addingTimeInterval(to)
            )
        }
        strip.layout = TimelineLayout(
            segments: [segment(1, from: 0, to: 100), segment(2, from: 3700, to: 3800)], now: start.addingTimeInterval(3800)
        )
        return (strip, window)
    }

    /// A click in a pause goes to the nearest recording: the end of the one before or the
    /// start of the one after, whichever is closer to the click.
    @Test func aClickInAPauseGoesToTheNearestRecording() throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        let track = try #require(strip.descendant(ofType: TimelineTrackView.self))
        // Zoomed out so the whole pause (102 s to 3700 s) is in view, the playhead at its end.
        strip.pointsPerSecond = 0.1
        strip.playheadOffset = 3700
        func click(atOffset offset: TimeInterval) throws {
            let x = track.x(for: offset)
            track.mouseDown(with: try mouseEvent(.leftMouseDown, x: x, in: window))
            track.mouseUp(with: try mouseEvent(.leftMouseUp, x: x, in: window))
        }
        try click(atOffset: 2500)
        #expect(strip.playheadOffset == 3700)
        // At this zoom a pixel is five seconds, which is as exactly as a position can be held.
        try click(atOffset: 500)
        #expect(abs(strip.playheadOffset - 102) <= 5)
        // A click on a recording goes to the moment clicked.
        try click(atOffset: 40)
        #expect(abs(strip.playheadOffset - 40) <= 5)
    }

    /// Scrolling that enters a pause carries on at the other side of it at once, so the
    /// gesture keeps its momentum, while the drawing glides there frame by frame.
    @Test func scrollingCrossesPausesAtOnceAndTheDrawingGlides() async throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        // The glide is driven by the display; this window is on screen but all but invisible.
        window.alphaValue = 0.02
        window.orderFrontRegardless()
        let track = try #require(strip.descendant(ofType: TimelineTrackView.self))
        var reported: [TimeInterval] = []
        strip.onScroll = { reported.append($0) }
        strip.playheadOffset = 3720

        // The scroll view moves 40 s back, into the pause. The timeline is at once where
        // the earlier recording ends (its last frame plus the 2 s tail).
        strip.scrollView.contentView.scroll(to: NSPoint(x: 3680 * pointsPerSecond, y: 0))
        #expect(strip.playheadOffset == 102)
        #expect(reported == [102])
        // The drawing starts where it was, at 3720 s under the playhead in the middle.
        #expect(abs(track.x(for: 3720) - 450) < 0.001)
        // From there it only ever closes in. (How many steps are seen depends on how busy
        // the main thread is with other tests, so their number is not checked.)
        var shifts = [abs(track.displayShift)]
        #expect(shifts[0] > 0)
        while track.displayShift != 0 {
            shifts.append(abs(track.displayShift))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(shifts == shifts.sorted(by: >) || Set(shifts).count == 1)
        #expect(abs(track.x(for: 102) - 450) < 0.001)
        // Scrolling was never held up: the position moved only by the jump.
        #expect(strip.playheadOffset == 102)

        // And forward again, out of the earlier recording into the pause.
        strip.scrollView.contentView.scroll(to: NSPoint(x: 110 * pointsPerSecond, y: 0))
        #expect(strip.playheadOffset == 3700)
        #expect(reported == [102, 3700])
    }

    /// A pause has a button at each edge that goes across it: forward from where recording
    /// stopped, back from where it resumed.
    @Test func aPauseHasASkipButtonAtEachEdge() throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        // In an unshown window nothing glides, so positions are final at once.
        var reported: [TimeInterval] = []
        strip.onScroll = { reported.append($0) }
        func button(_ direction: TimelineGapButton.Direction) -> TimelineGapButton? {
            strip.subviews.compactMap { $0 as? TimelineGapButton }.first { $0.direction == direction && !$0.isHidden }
        }
        // At the start of the later recording: its edge of the pause is at the playhead
        // (x 450), the other edge far out of view.
        strip.playheadOffset = 3700
        let backward = try #require(button(.backward))
        #expect(backward.frame.maxX <= 450 && backward.frame.maxX > 450 - 10)
        #expect(button(.forward) == nil)
        backward.performClick(nil)
        #expect(strip.playheadOffset == 102)

        // Now at the end of the earlier recording, where the forward button stands.
        let forward = try #require(button(.forward))
        #expect(forward.frame.minX >= 450 && forward.frame.minX < 450 + 10)
        #expect(button(.backward) == nil)
        forward.performClick(nil)
        #expect(reported == [102, 3700])
        #expect(strip.playheadOffset == 3700)

        // No pause, no buttons.
        strip.layout = TimelineLayout()
        #expect(button(.backward) == nil && button(.forward) == nil)
    }

    /// The arrow keys' movement: a distance on screen, which skips pauses like a scroll
    /// and stops at the ends.
    @Test func scrollingByADistanceMovesThatFarAndSkipsPauses() {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        var reported: [TimeInterval] = []
        strip.onScroll = { reported.append($0) }
        strip.playheadOffset = 3720
        strip.scroll(byPoints: -24)
        #expect(strip.playheadOffset == 3716)
        // 24 points further back would land in the pause; the movement crosses it.
        strip.playheadOffset = 3702
        strip.scroll(byPoints: -24)
        #expect(strip.playheadOffset == 102)
        // The timeline ends at 3800 s.
        strip.playheadOffset = 3799
        strip.scroll(byPoints: 24)
        #expect(strip.playheadOffset == 3800)
        #expect(reported == [3716, 102, 3800])
    }

    /// Dragging moves through a pause like through anything else.
    @Test func draggingDoesNotSkipPauses() throws {
        let (strip, window) = makeStripWithGap()
        defer { window.close() }
        let track = try #require(strip.descendant(ofType: TimelineTrackView.self))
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
        let converted = TimelineStripView.horizontal(vertical)
        let native = try scrollEvent(horizontal: 37, vertical: 0)
        #expect(converted.scrollingDeltaX == native.scrollingDeltaX && converted.scrollingDeltaY == 0)
        #expect(converted.deltaX == native.deltaX && converted.deltaY == 0)
        #expect(converted.hasPreciseScrollingDeltas == native.hasPreciseScrollingDeltas)

        // A swipe that is already mostly horizontal is passed through untouched.
        let mostlyHorizontal = try scrollEvent(horizontal: 30, vertical: 4)
        #expect(TimelineStripView.horizontal(mostlyHorizontal) === mostlyHorizontal)
    }
}

private extension NSView {
    func descendant<T: NSView>(ofType type: T.Type) -> T? {
        for subview in subviews {
            if let match = subview as? T ?? subview.descendant(ofType: type) { return match }
        }
        return nil
    }
}
