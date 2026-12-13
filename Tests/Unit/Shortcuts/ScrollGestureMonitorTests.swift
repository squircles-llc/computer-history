import AppKit
import Testing
@testable import App

/// Scrolling to open the timeline and continuing the same swipe after the window appears.
@MainActor @Suite struct ScrollGestureMonitorTests {
    private let own: pid_t = 42

    private func scroll(_ x: Int32 = 0, _ y: Int32 = 0, phase: Int64 = 0, momentum: Int64 = 0, flags: CGEventFlags = [], to process: pid_t = 43) throws -> CGEvent {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
        event.flags = flags
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(process))
        return event
    }

    @Test func discreteWheelsAndOwnWindows() throws {
        var gesture = ScrollGestureMonitor.Gesture.idle
        func takes(_ event: CGEvent) -> Bool {
            ScrollGestureMonitor.takes(event, ownProcess: own) { gesture.take($0, canStart: true) != nil }
        }
        let keys: CGEventFlags = [.maskControl, .maskAlternate]
        #expect(takes(try scroll(0, 12, flags: keys)))
        #expect(!takes(try scroll(0, 12, flags: keys, to: own)))
        #expect(!takes(try scroll(12, flags: .maskControl)))
        #expect(!takes(try scroll(12, flags: [.maskControl, .maskAlternate, .maskCommand])))
        #expect(!takes(try scroll(flags: keys)))
        #expect(!takes(try scroll(12)))
    }

    @Test(arguments: [CGEventFlags.maskAlternate, .maskControl, []])
    func releasingEitherKeyDoesNotInterruptTheSwipe(_ remaining: CGEventFlags) throws {
        var gesture = ScrollGestureMonitor.Gesture.idle
        let keys: CGEventFlags = [.maskControl, .maskAlternate]
        func take(_ event: CGEvent, overPanel: Bool = false) throws -> [NSEvent]? {
            gesture.take(try #require(NSEvent(cgEvent: event)), canStart: !overPanel)
        }
        #expect(try take(scroll(phase: 1, flags: keys))?.isEmpty == true)
        let first = try #require(try take(scroll(8, phase: 2, flags: keys)))
        #expect(first.map(\.phase) == [.began, .changed])
        #expect(try take(scroll(9, phase: 2, flags: remaining), overPanel: true)?.count == 1)
        #expect(try take(scroll(2, phase: 2))?.count == 1)
        #expect(try take(scroll(phase: 4), overPanel: true)?.first?.phase == .ended)
        #expect(try take(scroll(6, momentum: 1))?.count == 1)
        #expect(try take(scroll(4, momentum: 2))?.count == 1)
        #expect(try take(scroll(momentum: 3))?.count == 1)
        #expect(try take(scroll(3, phase: 1, flags: .maskAlternate), overPanel: true) == nil)
        #expect(try take(scroll(4, phase: 2)) == nil)
    }

    @Test func noMotionOrMomentumAloneCannotOpenTheTimeline() throws {
        var gesture = ScrollGestureMonitor.Gesture.idle
        let keys: CGEventFlags = [.maskControl, .maskAlternate]
        for event in [try scroll(phase: 1, flags: keys), try scroll(phase: 4), try scroll(6, momentum: 1, flags: keys)] {
            let events = gesture.take(try #require(NSEvent(cgEvent: event)), canStart: true)
            #expect(events?.isEmpty != false)
        }
    }

    @Test func closingTakesTheRemainingSwipeButNeverTheNextOne() throws {
        var gesture = ScrollGestureMonitor.Gesture.idle
        let keys: CGEventFlags = [.maskControl, .maskAlternate]
        func take(_ event: CGEvent) throws -> [NSEvent]? {
            gesture.take(try #require(NSEvent(cgEvent: event)), canStart: true)
        }
        #expect(try take(scroll(8, phase: 2, flags: keys)) == nil)
        #expect(try take(scroll(2, phase: 1, flags: keys))?.count == 1)
        gesture.cancel()
        #expect(try take(scroll(3, phase: 2, flags: keys))?.isEmpty == true)
        #expect(try take(scroll(phase: 4))?.isEmpty == true)
        #expect(try take(scroll(6, momentum: 1))?.isEmpty == true)
        #expect(try take(scroll(momentum: 3))?.isEmpty == true)
        #expect(try take(scroll(4, phase: 1)) == nil)
    }
}
