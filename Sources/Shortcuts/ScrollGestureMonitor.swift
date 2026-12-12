import AppKit
import OSLog

/// Takes the "scroll to open" gesture: scrolling while holding Control and Option, the
/// modifiers of the default shortcuts.
///
/// The gesture's scrolling is taken from the session's events by an event tap before any app
/// gets it, so the app under the pointer does not scroll its own content as the timeline
/// opens. Scrolling meant for this app's own windows, the open timeline among them, is left
/// to them. An event tap that changes events needs the Accessibility permission; without
/// it, the gesture is only watched, as any app may watch scrolling, and also reaches the
/// app under the pointer.
final class ScrollGestureMonitor {
    /// Called with the scroll distance in points; positive values move back in time.
    var onScroll: ((CGFloat) -> Void)?

    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            update()
        }
    }

    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    /// The watching that stands for the tap while the tap cannot be made.
    private var monitor: Any?
    private let logger = Logger(subsystem: "Shortcuts", category: "ScrollGestureMonitor")

    /// Makes the tap once the Accessibility permission allows it, or watches again when the
    /// permission was taken away.
    func permissionsDidChange() {
        update()
    }

    private func update() {
        guard isEnabled else { return stop() }
        // A tap that the system no longer lets through is made again, or given up.
        if let tap, !CGEvent.tapIsEnabled(tap: tap) { stop() }
        guard tap == nil else { return }
        if let tap = makeTap() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            self.tap = tap
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            tapSource = source
        } else if monitor == nil {
            logger.info("The scroll gesture is watched, not taken: no event tap without the Accessibility permission.")
            monitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                if let distance = Self.distance(of: event) { self?.onScroll?(distance) }
            }
        }
    }

    private func stop() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        tapSource = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// An active tap on the session's scrolling after the system has named the app each
    /// event goes to; `nil` when the system refuses it.
    private func makeTap() -> CFMachPort? {
        CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << CGEventType.scrollWheel.rawValue),
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                nonisolated(unsafe) let event = event
                // The tap runs on the main run loop.
                let isTaken = MainActor.assumeIsolated {
                    Unmanaged<ScrollGestureMonitor>.fromOpaque(info).takeUnretainedValue().takes(type, event)
                }
                return isTaken ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
    }

    /// Whether the tap takes an event, which then reaches no app.
    private func takes(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system turns a slow tap off; this one does little, so it is turned on again.
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        default:
            return Self.takes(event, ownProcess: ProcessInfo.processInfo.processIdentifier) { [weak self] in self?.onScroll?($0) }
        }
    }

    /// Whether the tap takes a scroll event: one of the gesture that goes to another app is
    /// taken, and its distance given to `take`; any other goes on to its app.
    static func takes(_ event: CGEvent, ownProcess: pid_t, take: (CGFloat) -> Void) -> Bool {
        guard event.type == .scrollWheel,
              event.getIntegerValueField(.eventTargetUnixProcessID) != Int64(ownProcess),
              let scroll = NSEvent(cgEvent: event), let distance = distance(of: scroll) else { return false }
        take(distance)
        return true
    }

    /// The distance in points of a scroll that is the gesture; `nil` for any other scroll.
    static func distance(of event: NSEvent) -> CGFloat? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == [.control, .option] else { return nil }
        // A swipe along either axis counts.
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        guard delta != 0 else { return nil }
        return event.hasPreciseScrollingDeltas ? delta : delta * 10
    }
}
