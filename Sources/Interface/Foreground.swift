import AppKit
import ApplicationServices
import OSLog

/// Brings this app, and the window or alert it opens, in front of the user. Every window
/// the app opens for the user is brought in through here: the overlay, Settings, About and
/// the alerts.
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
struct Foreground {
    /// Asks the system to make this app the active one.
    var requestActivation: () -> Void
    /// Makes this app the frontmost one; returns whether the system accepted.
    var makeFrontmost: () -> Bool
    /// The app that is frontmost now.
    var frontmostApplication: () -> NSRunningApplication?

    static var real: Foreground {
        Foreground(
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
            frontmostApplication: { NSWorkspace.shared.frontmostApplication }
        )
    }

    /// Makes this app the active one.
    /// - Returns: The app that was frontmost before, when it was another app.
    @discardableResult func bringForward() -> NSRunningApplication? {
        let frontmost = frontmostApplication()
        requestActivation()
        _ = makeFrontmost()
        return frontmost == .current ? nil : frontmost
    }

    /// Makes this app the active one and `window` its key window, in front.
    /// - Returns: The app that was frontmost before, when it was another app.
    @discardableResult func show(_ window: NSWindow) -> NSRunningApplication? {
        let previous = bringForward()
        window.makeKeyAndOrderFront(nil)
        return previous
    }

    /// Makes this app the active one and runs `alert` as a modal window.
    func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        bringForward()
        return alert.runModal()
    }

    /// Makes this app the active one and shows the standard About panel.
    func showAboutPanel(options: [NSApplication.AboutPanelOptionKey: Any]) {
        bringForward()
        NSApp.orderFrontStandardAboutPanel(options: options)
    }
}
