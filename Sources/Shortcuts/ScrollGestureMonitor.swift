import AppKit

/// Watches for the "scroll to open" gesture: holding Control and Option while scrolling,
/// the modifiers of the default shortcuts.
final class ScrollGestureMonitor {
    /// Called with the scroll distance in points; positive values move back in time.
    var onScroll: ((CGFloat) -> Void)?

    private var monitor: Any?

    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = isEnabled ? NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                guard modifiers == [.control, .option] else { return }
                // A swipe along either axis counts.
                let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
                guard delta != 0 else { return }
                self?.onScroll?(event.hasPreciseScrollingDeltas ? delta : delta * 10)
            } : nil
        }
    }
}
