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
    /// Returns whether the timeline took this event. The window can change during a swipe.
    var onScroll: ((NSEvent) -> Bool)?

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
                _ = self?.onScroll?(event)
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
            return Self.takes(event, ownProcess: ProcessInfo.processInfo.processIdentifier) { [weak self] in self?.onScroll?($0) ?? false }
        }
    }

    /// The panel receives events for this process itself. Deliver an event just once,
    /// and keep the original event and all its phases when opening the overlay.
    static func takes(_ event: CGEvent, ownProcess: pid_t, take: (NSEvent) -> Bool) -> Bool {
        guard event.type == .scrollWheel,
              event.getIntegerValueField(.eventTargetUnixProcessID) != Int64(ownProcess),
              let scroll = NSEvent(cgEvent: event) else { return false }
        return take(scroll)
    }

    /// A swipe can start over another app and finish over the overlay, or stay addressed
    /// to the other app throughout. Neither a change of destination nor lifting a modifier
    /// starts a new gesture. In particular the last Option-up must not turn a swipe into zoom.
    enum Gesture {
        case idle, pending(NSEvent), fingers, awaitingMomentum, momentum, discarding

        mutating func cancel() {
            if case .idle = self { return }
            self = .discarding
        }

        /// nil leaves the scroll with its original destination. An empty array takes
        /// it without moving the timeline, as when two fingers come to rest.
        mutating func take(_ event: NSEvent, canStart: Bool) -> [NSEvent]? {
            guard event.type == .scrollWheel else { return nil }
            let phase = event.phase
            let momentum = event.momentumPhase
            let discrete = phase.isEmpty && momentum.isEmpty
            let moves = event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0
            if phase == .mayBegin { self = .idle; return nil }
            if phase == .began || discrete {
                self = .idle
                guard canStart, event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.control, .option] else {
                    return nil
                }
                if discrete { return moves ? [event] : nil }
                self = moves ? .fingers : .pending(event)
                return moves ? [event] : []
            }

            let finished = phase == .cancelled || momentum == .ended || momentum == .cancelled
            switch self {
            case .idle:
                return nil
            case .discarding:
                if finished { self = .idle }
                return []
            case .pending(let beginning):
                if finished || phase == .ended || !momentum.isEmpty {
                    self = .idle
                    return []
                }
                guard moves else { return [] }
                self = .fingers
                return [beginning, event]
            case .awaitingMomentum, .momentum:
                guard !momentum.isEmpty else { self = .idle; return nil }
                self = finished ? .idle : .momentum
            case .fingers:
                if finished { self = .idle }
                else if phase == .ended { self = .awaitingMomentum }
                else if !momentum.isEmpty { self = .momentum }
            }
            return [event]
        }
    }
}
