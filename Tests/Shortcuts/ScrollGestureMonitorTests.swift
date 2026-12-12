import AppKit
import Testing
@testable import App

/// The scroll that opens the timeline is the app's alone: it does not also scroll the app
/// under the pointer.
@MainActor @Suite struct ScrollGestureMonitorTests {
    private func scroll(by delta: Int32, flags: CGEventFlags, to process: pid_t) throws -> CGEvent {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
        event.flags = flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(process))
        return event
    }

    @Test func theGesturesScrollIsTakenFromOtherApps() throws {
        let own = ProcessInfo.processInfo.processIdentifier
        var taken: [CGFloat] = []
        // Control and Option, to another app: the gesture's, which reaches no app.
        #expect(ScrollGestureMonitor.takes(try scroll(by: 12, flags: [.maskControl, .maskAlternate], to: own + 1), ownProcess: own) { taken.append($0) })
        #expect(taken.count == 1 && taken[0] != 0)
        // To this app's own windows, the open timeline among them: left to them.
        #expect(!ScrollGestureMonitor.takes(try scroll(by: 12, flags: [.maskControl, .maskAlternate], to: own), ownProcess: own) { taken.append($0) })
        // Without both modifiers, or with another as well: an ordinary scroll.
        #expect(!ScrollGestureMonitor.takes(try scroll(by: 12, flags: [.maskControl], to: own + 1), ownProcess: own) { taken.append($0) })
        #expect(!ScrollGestureMonitor.takes(try scroll(by: 12, flags: [.maskControl, .maskAlternate, .maskCommand], to: own + 1), ownProcess: own) { taken.append($0) })
        #expect(taken.count == 1)
    }
}
