import AppKit
import ApplicationServices
import Carbon

/// What `InputEventRecorder` asks about the Mac when the user does something. The app runs
/// with `real`, which asks the system and, through the Accessibility API, the other apps; a
/// test gives its own.
nonisolated struct InputContext: Sendable {
    /// The app in front, which an event belongs to, and whether its window in front is a
    /// private browser window or may be one (`PrivateWindows.leavesOut`).
    struct Front: Sendable {
        var bundleID: String?
        var isPrivateWindow = false
    }

    var front: @Sendable () async -> Front
    /// The app of a running process, by its bundle identifier.
    var bundleID: @Sendable (pid_t) -> String?
    /// Whether what is typed now is a secret: the system's secure input is on, or a
    /// password field has the keyboard.
    var isSecureEntry: @Sendable () -> Bool
    /// What is under a point of the screen, in global display coordinates.
    var element: @Sendable (CGPoint) -> InputElement?

    static func real(privateWindows: PrivateWindows) -> InputContext {
        InputContext(
            front: {
                let application = await MainActor.run { NSWorkspace.shared.frontmostApplication }
                guard let application, let bundleID = application.bundleIdentifier else { return Front(bundleID: application?.bundleIdentifier) }
                return Front(
                    bundleID: bundleID,
                    isPrivateWindow: privateWindows.leavesOut(
                        processID: application.processIdentifier, bundleID: bundleID, windowID: frontWindowNumber(of: application.processIdentifier)
                    )
                )
            },
            bundleID: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
            isSecureEntry: { IsSecureEventInputEnabled() || isPasswordFieldFocused() },
            element: { element(at: $0, privateWindows: privateWindows) }
        )
    }

    private static func string(_ attribute: String, of element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
    }

    /// The window server's number of an app's window in front: its focused window, through
    /// the Accessibility API, or else its frontmost window in the window server's list.
    private static func frontWindowNumber(of processID: pid_t) -> CGWindowID? {
        if AXIsProcessTrusted(), let number = AccessibilityWindows.focusedWindowNumber(of: processID) { return number }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        let front = windows.first { $0[kCGWindowOwnerPID] as? pid_t == processID && $0[kCGWindowLayer] as? Int == 0 }
        return front?[kCGWindowNumber] as? CGWindowID
    }

    private static func element(at location: CGPoint, privateWindows: PrivateWindows) -> InputElement? {
        guard AXIsProcessTrusted() else { return nil }
        // Another app that is slow to answer must not hold up the events behind this one.
        AccessibilityMessaging.prepare()
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(location.x), Float(location.y), &found) == .success,
              let found else { return nil }
        let subrole = string(kAXSubroleAttribute, of: found)
        var processIdentifier: pid_t = 0
        let application = AXUIElementGetPid(found, &processIdentifier) == .success
            ? NSRunningApplication(processIdentifier: processIdentifier) : nil
        var value: AnyObject?
        let window = AXUIElementCopyAttributeValue(found, kAXWindowAttribute as CFString, &value) == .success
            && value.map({ CFGetTypeID($0) == AXUIElementGetTypeID() }) == true ? value as! AXUIElement? : nil
        let isInPrivateWindow = application.flatMap { application in
            application.bundleIdentifier.map {
                privateWindows.leavesOut(processID: application.processIdentifier, bundleID: $0, windowID: window.flatMap(AccessibilityWindows.number(of:)))
            }
        } ?? false
        return InputElement(
            role: string(kAXRoleAttribute, of: found), subrole: subrole,
            // What a password field shows is its dots; its name is enough.
            title: string(kAXTitleAttribute, of: found) ?? string(kAXDescriptionAttribute, of: found),
            identifier: string(kAXIdentifierAttribute, of: found),
            bundleID: application?.bundleIdentifier, applicationName: application?.localizedName,
            window: window.flatMap { string(kAXTitleAttribute, of: $0) },
            isInPrivateWindow: isInPrivateWindow
        )
    }

    private static func isPasswordFieldFocused() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        AccessibilityMessaging.prepare()
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        return string(kAXSubroleAttribute, of: focused as! AXUIElement) == (kAXSecureTextFieldSubrole as String)
    }
}
