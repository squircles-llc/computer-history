import AppKit
import ApplicationServices
import Carbon

/// What `InputEventRecorder` asks about the Mac when the user does something. The app runs
/// with `real`, which asks the system and, through the Accessibility API, the other apps; a
/// test gives its own.
nonisolated struct InputContext: Sendable {
    /// The app in front, which an event belongs to.
    var frontBundleID: @Sendable () async -> String?
    /// The app of a running process, by its bundle identifier.
    var bundleID: @Sendable (pid_t) -> String?
    /// Whether what is typed now is a secret: the system's secure input is on, or a
    /// password field has the keyboard.
    var isSecureEntry: @Sendable () -> Bool
    /// What is under a point of the screen, in global display coordinates.
    var element: @Sendable (CGPoint) -> InputElement?

    static let real = InputContext(
        frontBundleID: { await MainActor.run { NSWorkspace.shared.frontmostApplication?.bundleIdentifier } },
        bundleID: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
        isSecureEntry: { IsSecureEventInputEnabled() || isPasswordFieldFocused() },
        element: element(at:)
    )

    private static func string(_ attribute: String, of element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
    }

    private static func element(at location: CGPoint) -> InputElement? {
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
        var window: AnyObject?
        let windowTitle = AXUIElementCopyAttributeValue(found, kAXWindowAttribute as CFString, &window) == .success
            && window.map({ CFGetTypeID($0) == AXUIElementGetTypeID() }) == true
            ? string(kAXTitleAttribute, of: window as! AXUIElement) : nil
        return InputElement(
            role: string(kAXRoleAttribute, of: found), subrole: subrole,
            // What a password field shows is its dots; its name is enough.
            title: string(kAXTitleAttribute, of: found) ?? string(kAXDescriptionAttribute, of: found),
            identifier: string(kAXIdentifierAttribute, of: found),
            bundleID: application?.bundleIdentifier, applicationName: application?.localizedName, window: windowTitle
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
