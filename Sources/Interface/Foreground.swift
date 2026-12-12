import AppKit
import ApplicationServices
import OSLog

/// Brings this app, and what it opens for the user, in front of the user, gives the app its
/// menu bar while one of its windows is open, and gives the keyboard back to the app that
/// had it when what the app opened goes away. Every window, panel and alert the app opens for
/// the user comes in through here: the overlay, Settings, About, the alerts, the save panel and
/// the confirmations.
///
/// Since macOS 14 activation is a request that the system may decline (`NSApplication.activate()`),
/// and a window that an inactive app orders in goes below the active app's windows. The
/// system declines the request when it comes later than the user's last input elsewhere: a
/// window that is built after the user chose it from the menu bar can come too late, and
/// a request from a shortcut or a script has no input of the app's own behind it. Setting
/// `kAXFrontmostAttribute` on the app's own accessibility element makes it the active app
/// at once, is not declined, and needs no Accessibility permission. Both are asked, the
/// public request first, and the window is ordered in after them, so that it comes in
/// front as the key window.
///
/// The app lives in the menu bar: it is an accessory app, which has no menu bar of its own
/// and no Dock icon. While one of its windows is open (Settings, the About panel) it is a
/// regular app, so that the menu bar is the app's while the window is in front, and so it
/// has a Dock icon and is in the app switcher; the system ties the three together. The
/// policy is changed before the app is activated: the menu bar follows the activation, and
/// an app that becomes regular while it is already active keeps the other app's menu bar.
/// The overlay, the alerts and the save panel are not windows of this kind: they come and go
/// with one action of the user and change neither the menu bar nor the Dock.
final class Foreground {
    /// The parts of the Mac that bringing the app forward works through; tests give their own.
    struct System {
        /// Asks the system to make this app the active one.
        var requestActivation: () -> Void
        /// Makes this app the frontmost one; returns whether the system accepted.
        var makeFrontmost: () -> Bool
        /// The app that is frontmost now.
        var frontmostApplication: () -> NSRunningApplication?
        /// Whether this app is the active one.
        var isActive: () -> Bool
        /// This app's key window.
        var keyWindow: () -> NSWindow?
        var setActivationPolicy: (NSApplication.ActivationPolicy) -> Void
        /// The screen the pointer is on.
        var pointerScreen: () -> NSScreen?
        /// Orders a window in as the key window.
        var orderIn: (NSWindow) -> Void
        /// Orders a window in front without making it key or activating the app.
        var orderInWithoutFocus: (NSWindow) -> Void
        var runModal: (NSAlert) -> NSApplication.ModalResponse
        /// Ends a running alert's modal session without an answer, so that `runModal` returns
        /// `.abort`.
        var abortModal: (NSAlert) -> Void
        var beginSavePanel: (NSSavePanel, @escaping (NSApplication.ModalResponse) -> Void) -> Void
        /// Orders the standard About panel in and gives its window.
        var orderInAboutPanel: ([NSApplication.AboutPanelOptionKey: Any]) -> NSWindow?
        /// Makes another app the active one.
        var activate: (NSRunningApplication) -> Void

        static var real: System {
            System(
                requestActivation: { NSApp.activate() },
                makeFrontmost: {
                    let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
                    let result = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    guard result == .success else {
                        Logger(subsystem: "Interface", category: "Foreground").error("The app could not make itself frontmost: \(result.rawValue)")
                        return false
                    }
                    return true
                },
                frontmostApplication: { NSWorkspace.shared.frontmostApplication },
                isActive: { NSApp.isActive },
                keyWindow: { NSApp.keyWindow },
                setActivationPolicy: { NSApp.setActivationPolicy($0) },
                pointerScreen: { NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main },
                orderIn: { $0.makeKeyAndOrderFront(nil) },
                orderInWithoutFocus: { $0.orderFrontRegardless() },
                runModal: { $0.runModal() },
                abortModal: { alert in
                    // Only the alert's own session: another may run above it.
                    guard NSApp.modalWindow === alert.window else { return }
                    NSApp.abortModal()
                },
                beginSavePanel: { panel, completion in panel.begin(completionHandler: completion) },
                orderInAboutPanel: { options in
                    NSApp.orderFrontStandardAboutPanel(options: options)
                    // The app is active, so the panel it has just ordered in is its key window.
                    return NSApp.keyWindow
                },
                activate: { application in
                    NSApp.yieldActivation(to: application)
                    application.activate()
                }
            )
        }
    }

    private let system: System
    private let logger = Logger(subsystem: "Interface", category: "Foreground")
    /// The windows that are open, which make the app a regular one.
    private var windows: [NSWindow] = []
    /// The policy last set, so that it is set only when it changes. The app starts as an
    /// accessory app (`LSUIElement`).
    private var policy = NSApplication.ActivationPolicy.accessory
    /// The app that was frontmost when this app was brought forward, given the keyboard back
    /// when what was brought in goes away. Forgotten when this app stops being the active one.
    private var previousApplication: NSRunningApplication?
    /// Whether the About panel is being ordered in, before its window is known.
    private var isOpeningAboutPanel = false
    private let notificationCenter: NotificationCenter
    private var observers: [any NSObjectProtocol] = []

    /// Whether the app has a Dock icon, and its menu bar when it is active, also while none
    /// of its windows is open.
    var showsInDock = false {
        didSet { applyPolicy() }
    }

    init(system: System, notificationCenter: NotificationCenter = .default) {
        self.system = system
        self.notificationCenter = notificationCenter
        observers.append(notificationCenter.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { [weak self] notification in
            guard let window = notification.object as? NSWindow else { return }
            let identifier = ObjectIdentifier(window)
            MainActor.assumeIsolated { self?.windowWillClose(identifier) }
        })
        observers.append(notificationCenter.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.previousApplication = nil }
        })
    }

    isolated deinit {
        for observer in observers { notificationCenter.removeObserver(observer) }
    }

    /// Whether one of the app's windows is open.
    var hasOpenWindow: Bool { !windows.isEmpty }

    /// Makes this app the active one, and remembers the app that was in front.
    func bringForward() {
        if let frontmost = system.frontmostApplication(), frontmost != .current {
            previousApplication = frontmost
        }
        system.requestActivation()
        _ = system.makeFrontmost()
    }

    /// Makes `window` one of the app's open windows and brings it in front as the key window.
    func show(_ window: NSWindow) {
        open(window)
        bringForward()
        system.orderIn(window)
    }

    /// Shows the standard About panel as one of the app's open windows.
    func showAboutPanel(options: [NSApplication.AboutPanelOptionKey: Any]) {
        // The system makes the panel as it orders it in, so the app counts as having a
        // window open from before the panel exists until the panel is known.
        isOpeningAboutPanel = true
        applyPolicy()
        bringForward()
        let panel = system.orderInAboutPanel(options)
        isOpeningAboutPanel = false
        if let panel {
            open(panel)
        } else {
            logger.fault("The About panel was not the key window once it was ordered in")
            applyPolicy()
        }
    }

    /// The screen the user is at, where the overlay and the confirmations open: the one the
    /// pointer is on.
    var pointerScreen: NSScreen? { system.pointerScreen() }

    /// Brings the overlay in front. It is not one of the app's windows: the app stays as it
    /// is in the menu bar and the Dock.
    func showOverlay(_ panel: NSPanel) {
        bringForward()
        system.orderIn(panel)
    }

    /// Shows a window that takes no input, such as a confirmation, in front of everything,
    /// leaving the app, the menu bar and the keyboard as they are.
    func showConfirmation(_ window: NSWindow) {
        system.orderInWithoutFocus(window)
    }

    /// Gives the keyboard back once the overlay has gone.
    func overlayDidClose() {
        giveBackIfNothingShown()
    }

    /// Runs `alert` as a modal window in front, and gives the keyboard back after it.
    func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        bringForward()
        let response = system.runModal(alert)
        giveBackIfNothingShown()
        return response
    }

    /// Closes `alert` while it runs, changing nothing: its `runModal` returns `.abort`.
    func abort(_ alert: NSAlert) {
        system.abortModal(alert)
    }

    /// Shows `panel` in front, and gives the keyboard back once it has been answered.
    func begin(_ panel: NSSavePanel, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        bringForward()
        system.beginSavePanel(panel) { [weak self] response in
            completion(response)
            self?.giveBackIfNothingShown()
        }
    }

    private func open(_ window: NSWindow) {
        if !windows.contains(where: { $0 === window }) { windows.append(window) }
        applyPolicy()
    }

    private func windowWillClose(_ window: ObjectIdentifier) {
        guard let index = windows.firstIndex(where: { ObjectIdentifier($0) == window }) else { return }
        windows.remove(at: index)
        // The app becomes an accessory again with its last window; when it is the active app
        // then, the system makes the app that was in front before it the active one.
        applyPolicy()
    }

    private func applyPolicy() {
        let wanted: NSApplication.ActivationPolicy = showsInDock || !windows.isEmpty || isOpeningAboutPanel ? .regular : .accessory
        guard wanted != policy else { return }
        policy = wanted
        system.setActivationPolicy(wanted)
    }

    /// Makes the app that was in front the active one again, unless the user has moved on:
    /// to another app, or to one of this app's own windows.
    private func giveBackIfNothingShown() {
        guard system.isActive(), system.keyWindow() == nil, let previousApplication, !previousApplication.isTerminated else { return }
        self.previousApplication = nil
        system.activate(previousApplication)
    }
}
