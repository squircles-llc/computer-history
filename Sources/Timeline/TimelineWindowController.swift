import AppKit
import OSLog

/// Shows and hides the full-screen timeline overlay.
final class TimelineWindowController: NSObject, NSWindowDelegate {
    private final class OverlayPanel: NSPanel {
        /// Offered every scroll and pinch event first; returns whether it consumed the event.
        var gestureHandler: ((NSEvent) -> Bool)?
        /// Offered every key equivalent first; returns whether it performed a shortcut.
        var shortcutHandler: ((NSEvent) -> Bool)?

        /// Offered every key press that no view used; returns whether it performed a key.
        var keyHandler: ((NSEvent) -> Bool)?

        override var canBecomeKey: Bool { true }

        // Key presses end up here when no view took them, whichever control has the
        // keyboard focus and also when none has, so the overlay's keys always work.
        override func keyDown(with event: NSEvent) {
            if keyHandler?(event) != true { super.keyDown(with: event) }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            shortcutHandler?(event) == true || super.performKeyEquivalent(with: event)
        }

        // Scrolling anywhere on the overlay scrubs the timeline and pinching zooms it,
        // whatever view is under the pointer (the text selection layer over a frame, or the
        // glass of the controls, would otherwise swallow the event).
        override func sendEvent(_ event: NSEvent) {
            // Control shortcuts can arrive as ordinary key presses. Offer them to the
            // overlay before a field editor interprets them as editing commands.
            if event.type == .keyDown, event.modifierFlags.contains(.control), shortcutHandler?(event) == true { return }
            if event.type == .scrollWheel || event.type == .magnify, gestureHandler?(event) == true { return }
            super.sendEvent(event)
        }
    }

    var onOpenSettings: ((SettingsDestination?) -> Void)? {
        get { viewController.onOpenSettings }
        set { viewController.onOpenSettings = newValue }
    }

    private let services: AppServices
    private let foreground: Foreground
    private let panel: OverlayPanel
    private let viewController: TimelineViewController
    private let toasts: ToastPresenter
    /// The opening under way: from the request to the overlay on screen, or to its end
    /// without being shown.
    private(set) var opening: Task<Void, Never>?
    private var isOpening: Bool { opening != nil }
    /// Whether the overlay that is being opened is not to come on screen: the shortcut was
    /// pressed again while it was prepared, which asks for it to be closed.
    private var isOpeningCancelled = false
    /// The display the overlay covers, from the request to open it until it is closed.
    private var coveredDisplay: DisplayFrame?
    private var displayObserver: (any NSObjectProtocol)?
    /// Whether an alert of the overlay's own waits for its answer.
    private var isAsking = false
    private var gesture = ScrollGestureMonitor.Gesture.idle
    /// Preserve phases, direction changes and momentum while the library is opening.
    private var scrollsWhileOpening: [NSEvent]?
    /// When the overlay was last closed.
    private var closeInstant: ContinuousClock.Instant?
    /// Closed for longer than this, the overlay starts over at the present with an empty
    /// search the next time it opens.
    private static let resetDelay: Duration = .seconds(30)
    /// Marks how long the overlay takes from being asked to open to being on screen
    /// (Instruments' Points of Interest, or `log stream --signpost`).
    private let signposter = OSSignposter(subsystem: "Timeline", category: .pointsOfInterest)

    init(services: AppServices, foreground: Foreground) {
        self.services = services
        self.foreground = foreground
        let toasts = ToastPresenter(motion: services.motion, display: { foreground.pointerDisplay }, orderIn: { foreground.showConfirmation($0) })
        self.toasts = toasts
        viewController = TimelineViewController(services: services, toasts: toasts)
        // Not deferred: the window must exist from launch, because screen capture can only
        // exclude this app once the system lists it, which takes a window.
        panel = OverlayPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.contentViewController = viewController
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // A transparent window lets events fall through its clear areas unless told not to;
        // the overlay must receive scrolling everywhere, also at "Now" where it is clear.
        panel.ignoresMouseEvents = false
        // Above the menu bar, below menus and popovers.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        // The overlay covers its screen exactly. Nothing may move, resize, tile or cycle to
        // it: not the user, not the system's window tiling, not a window manager.
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .fullScreenDisallowsTiling, .ignoresCycle]
        panel.animationBehavior = .none
        panel.delegate = self
        viewController.onClose = { [weak self] in self?.close() }
        viewController.beginSavePanel = { [foreground] in foreground.begin($0, completion: $1) }
        viewController.presentError = { [foreground] in _ = foreground.runModal(NSAlert(error: $0)) }
        viewController.ask = { [weak self, foreground, panel] alert in
            self?.isAsking = true
            defer { self?.isAsking = false }
            // Run from a turn of the run loop, the alert leaves the main queue running
            // (`Notices.openAlert(for:whenEnded:)`).
            return await withCheckedContinuation { answered in
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated {
                        // A modal session gives the alert its own level as it begins, which is
                        // below the overlay's, so it is raised once the session runs.
                        RunLoop.main.perform(inModes: [.modalPanel]) {
                            MainActor.assumeIsolated {
                                if panel.isVisible { alert.window.level = panel.level + 1 }
                            }
                        }
                        answered.resume(returning: foreground.runModal(alert))
                    }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }
        panel.keyHandler = { [viewController] in viewController.performKey(with: $0) }
        panel.gestureHandler = { [weak self] event in
            guard let self else { return false }
            return takeScroll(event, canStart: !viewController.isOverSearch(event)) || viewController.handleGesture(event)
        }
        panel.shortcutHandler = { [viewController] in viewController.performShortcut(with: $0) }
        displayObserver = foreground.notificationCenter.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysDidChange() }
        }
    }

    isolated deinit {
        if let displayObserver { foreground.notificationCenter.removeObserver(displayObserver) }
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() {
        if isVisible {
            close()
        } else if isOpening {
            // Each press asks for the other state: an opening pressed again does not show.
            isOpeningCancelled.toggle()
        } else {
            show()
        }
    }

    /// Opens the overlay on the screen under the pointer.
    func show() {
        guard !isVisible, !isOpening else { return }
        open(closeInstant.map { ContinuousClock.now - $0 < Self.resetDelay } ?? false ? .resumed : .present)
    }

    /// The event tap and the panel are two routes for one swipe. The strip takes the
    /// entire gesture even if the pointer ends over the search panel.
    func takeScroll(_ event: NSEvent, canStart: Bool = true) -> Bool {
        guard let events = gesture.take(event, canStart: canStart) else { return false }
        if !events.isEmpty {
            if scrollsWhileOpening != nil {
                scrollsWhileOpening?.append(contentsOf: events)
            } else if isVisible || isOpening {
                viewController.scroll(events)
            } else {
                open(.present, scrolls: events)
            }
        }
        return true
    }

    /// Opens the overlay at a moment a link named, or goes to it when the overlay is open.
    func show(_ date: Date) {
        if isVisible {
            viewController.show(date)
        } else if !isOpening {
            open(.moment(date))
        }
    }

    private func open(_ place: TimelineViewController.Opening, scrolls: [NSEvent] = []) {
        isOpeningCancelled = false
        scrollsWhileOpening = scrolls
        let display = foreground.pointerDisplay
        cover(display)
        let interval = signposter.beginInterval("Open", id: signposter.makeSignpostID(), "\(place == .resumed ? "resuming" : "starting over")")
        opening = Task {
            // The overlay is ordered in only once it shows the moment it opens on: its
            // fade-in is the one change the user sees.
            await viewController.prepare(on: display?.id, opening: place) {
                defer { scrollsWhileOpening = nil }
                return isOpeningCancelled ? [] : scrollsWhileOpening ?? []
            }
            guard !isOpeningCancelled else {
                // Prepared but never shown: closed as it is, so the next opening within the
                // reset delay finds it as this one left it.
                opening = nil
                coveredDisplay = nil
                gesture.cancel()
                closeInstant = .now
                viewController.willClose(animated: false)
                signposter.endInterval("Open", interval)
                return
            }
            panel.alphaValue = 0
            // The app stays the frontmost one while the overlay is up: the system delivers
            // trackpad gestures such as the pinch only to the frontmost app (scrolling goes
            // to whatever is under the pointer, which is why that alone works without).
            foreground.showOverlay(panel)
            viewController.didOpen(isVisible: panel.occlusionState.contains(.visible))
            signposter.endInterval("Open", interval)
            opening = nil
            await withCheckedContinuation { (shown: CheckedContinuation<Void, Never>) in
                services.motion.fade(0.15, { panel.animator().alphaValue = 1 }, { shown.resume() })
            }
        }
    }

    /// Puts the panel over `display`, at exactly its size.
    private func cover(_ display: DisplayFrame?) {
        coveredDisplay = display
        let frame = display?.frame ?? .zero
        guard frame != panel.frame else { return }
        // The overlay has exactly one size, its display's, so no edge can be dragged.
        panel.minSize = frame.size
        panel.maxSize = frame.size
        panel.setFrame(frame, display: panel.isVisible)
    }

    /// The system moves no window to follow a display whose resolution or place among the
    /// displays changed, so the overlay follows the display it covers itself, and goes to
    /// the display the pointer is on when its own is gone.
    private func displaysDidChange() {
        guard let covered = coveredDisplay else { return }
        let display = covered.id.flatMap { foreground.display($0) } ?? foreground.pointerDisplay
        guard display != covered else { return }
        cover(display)
        viewController.cover(display?.id)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        viewController.visibilityChanged(panel.occlusionState.contains(.visible))
    }

    /// - Parameter animated: Whether the overlay fades out; not when the app quits.
    func close(animated: Bool = true) {
        guard panel.isVisible else { return }
        coveredDisplay = nil
        gesture.cancel()
        closeInstant = .now
        viewController.willClose(animated: animated)
        guard animated else { return panel.orderOut(nil) }
        services.motion.fade(0.12, { panel.animator().alphaValue = 0 }, { [self] in
            panel.orderOut(nil)
            foreground.overlayDidClose()
        })
    }

    /// Adds a marker at the moment being viewed or deletes the one there, or adds one at the
    /// present moment when the overlay is closed.
    func toggleMarker() {
        if isVisible {
            viewController.toggleMarker()
        } else {
            Task {
                do {
                    try await services.library.addMarker(at: Date())
                    toasts.show(symbol: MarkerSymbol.marker, title: TimelineViewController.markerAdded)
                } catch {
                    NSSound.beep()
                }
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        // Popovers, menus and the overlay's own alert take key status without the user leaving it.
        DispatchQueue.main.async { [self] in
            guard panel.isVisible, !panel.isKeyWindow, !isAsking else { return }
            if let keyWindow = NSApp.keyWindow, keyWindow.parent === panel { return }
            close()
        }
    }
}
