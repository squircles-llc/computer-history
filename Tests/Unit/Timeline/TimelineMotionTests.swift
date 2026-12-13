import AppKit
import Testing
@testable import App

/// With Reduce Motion, nothing of the timeline moves by itself: a jump is drawn at once
/// and the pictures of a pause keep their size.
@MainActor @Suite struct TimelineMotionTests {
    /// A window that says it is on screen without being ordered in, so that the strip in it
    /// decides as on screen whether a jump glides.
    private final class ShownWindow: NSWindow {
        override var isVisible: Bool { true }
    }

    private static func motion(reducing: Bool) -> Motion {
        Motion(run: Motion.test.run, reducesMotion: { reducing })
    }

    /// How far the drawing still has to travel right after a jump of an hour.
    private func shiftAfterSkipping(reducesMotion: Bool) throws -> CGFloat {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let window = ShownWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 44), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 900, height: 44), motion: Self.motion(reducing: reducesMotion))
        window.contentView?.addSubview(strip)
        strip.layout = TimelineLayout(windows: [frontWindow(
            id: 1, bundleID: "com.apple.finder", appName: "Finder", windowTitle: nil, url: nil, displayID: 1,
            startDate: start, endDate: start.addingTimeInterval(7200)
        )], now: start.addingTimeInterval(7200))
        strip.pointsPerSecond = 8
        strip.playheadOffset = 600
        strip.skip(to: 4200)
        #expect(strip.playheadOffset == 4200)
        return try #require(strip.descendants(ofType: TimelineTrackView.self).first).displayShift
    }

    @Test func aJumpGlidesOnlyWithoutReduceMotion() throws {
        #expect(try shiftAfterSkipping(reducesMotion: false) != 0)
        #expect(try shiftAfterSkipping(reducesMotion: true) == 0)
    }

    @Test func thePicturesOfAPauseKeepTheirSizeWithReduceMotion() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 400, height: 250), motion: Self.motion(reducing: true))
        for progress in [0.0, 0.3, 1.0] {
            view.progress = progress
            let pictures = try #require(view.subviews.first?.layer?.sublayers)
            for picture in pictures { #expect(CATransform3DIsIdentity(picture.transform)) }
        }
    }
}
