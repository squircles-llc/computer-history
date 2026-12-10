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
            if event.type == .scrollWheel || event.type == .magnify, gestureHandler?(event) == true { return }
            super.sendEvent(event)
        }
    }

    var onOpenSettings: (() -> Void)? {
        get { viewController.onOpenSettings }
        set { viewController.onOpenSettings = newValue }
    }

    private let services: AppServices
    private let panel: OverlayPanel
    private let viewController: TimelineViewController
    private var isOpening = false
    /// Scrolling of the open gesture that came after the overlay began to open.
    private var scrubPointsWhileOpening: CGFloat = 0
    /// The app that was frontmost when the overlay opened, made frontmost again when it closes.
    private var previousApplication: NSRunningApplication?
    /// When the overlay was last closed.
    private var closeInstant: ContinuousClock.Instant?
    /// Closed for longer than this, the overlay starts over at the present with an empty
    /// search the next time it opens.
    private static let resetDelay: Duration = .seconds(30)
    /// Marks how long the overlay takes from being asked to open to being on screen
    /// (Instruments' Points of Interest, or `log stream --signpost`).
    private let signposter = OSSignposter(subsystem: "Timeline", category: .pointsOfInterest)

    init(services: AppServices) {
        self.services = services
        viewController = TimelineViewController(services: services)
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
        panel.keyHandler = { [viewController] in viewController.performKey(with: $0) }
        panel.gestureHandler = { [viewController] in viewController.handleGesture($0) }
        panel.shortcutHandler = { [viewController] in viewController.performShortcut(with: $0) }
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() {
        if isVisible { close() } else { show() }
    }

    /// Opens the overlay on the screen under the pointer.
    /// - Parameter scrubPoints: Scrolling already performed, when the scroll gesture opens
    ///   the overlay. The gesture scrolls back from the present, so it always starts there.
    func show(scrubbingByPoints scrubPoints: CGFloat? = nil) {
        guard !isVisible else {
            if let scrubPoints { viewController.scrub(byPoints: scrubPoints) }
            return
        }
        guard !isOpening else {
            // The gesture goes on while the overlay is prepared; none of it is lost.
            if let scrubPoints { scrubPointsWhileOpening += scrubPoints }
            return
        }
        // Reopened soon after closing, the overlay is as it was left; later, or when opened
        // by scrolling, it starts over.
        if let scrubPoints {
            open(.scrolled(byPoints: scrubPoints))
        } else {
            open(closeInstant.map { ContinuousClock.now - $0 < Self.resetDelay } ?? false ? .resumed : .present)
        }
    }

    /// Opens the overlay at a moment a link named, or goes to it when the overlay is open.
    func show(_ date: Date) {
        if isVisible {
            viewController.show(date)
        } else if !isOpening {
            open(.moment(date))
        }
    }

    private func open(_ place: TimelineViewController.Opening) {
        isOpening = true
        scrubPointsWhileOpening = 0
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let frame = screen?.frame ?? .zero
        // The overlay has exactly one size, its screen's, so no edge can be dragged.
        panel.minSize = frame.size
        panel.maxSize = frame.size
        panel.setFrame(frame, display: false)
        let interval = signposter.beginInterval("Open", id: signposter.makeSignpostID(), "\(place == .resumed ? "resuming" : "starting over")")
        Task {
            // The overlay is ordered in only once it shows the moment it opens on: its
            // fade-in is the one change the user sees.
            await viewController.prepare(on: screen?.displayID, opening: place)
            panel.alphaValue = 0
            bringApplicationForward()
            panel.makeKeyAndOrderFront(nil)
            signposter.endInterval("Open", interval)
            if scrubPointsWhileOpening != 0 { viewController.scrub(byPoints: scrubPointsWhileOpening) }
            isOpening = false
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                panel.animator().alphaValue = 1
            }
        }
    }

    /// Makes this app the frontmost one, which it stays while the overlay is up. The system
    /// delivers trackpad gestures such as the pinch only to the frontmost app (scrolling
    /// goes to whatever is under the pointer, which is why that alone works without).
    private func bringApplicationForward() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost != .current { previousApplication = frontmost }
        NSApp.activate()
        // Activation is a request, and the system declines it while another app is in use
        // and has not yielded, which is always the case when a shortcut opens the overlay.
        // Setting the accessibility attribute on the app's own element is not subject to
        // that, and works without the Accessibility permission.
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    /// - Parameter animated: Whether the overlay fades out; not when the app quits.
    func close(animated: Bool = true) {
        guard panel.isVisible else { return }
        closeInstant = .now
        viewController.willClose(animated: animated)
        guard animated else { return panel.orderOut(nil) }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        } completionHandler: { [self] in
            MainActor.assumeIsolated {
                panel.orderOut(nil)
                // Hand the keyboard back to the app that had it, unless the user has moved
                // on to another app or to one of this app's own windows.
                if NSApp.isActive, NSApp.keyWindow == nil, let previousApplication {
                    NSApp.yieldActivation(to: previousApplication)
                    previousApplication.activate()
                }
                previousApplication = nil
            }
        }
    }

    /// Stars the moment being viewed, or the present moment when the overlay is closed.
    func starMoment() {
        if isVisible {
            viewController.toggleStar()
        } else {
            Task {
                do {
                    try await services.library.addStar(at: Date())
                    ToastPresenter.shared.show(symbolName: "star.fill", title: "Starred")
                } catch {
                    NSSound.beep()
                }
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        // Popovers and menus of the overlay take key status without the user leaving it.
        DispatchQueue.main.async { [self] in
            guard panel.isVisible, !panel.isKeyWindow else { return }
            if let keyWindow = NSApp.keyWindow, keyWindow.parent === panel { return }
            close()
        }
    }
}
