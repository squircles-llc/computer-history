import AppKit
import ApplicationServices
import Carbon
import Synchronization

/// Reports the text selected in the element that has keyboard focus. Needs the
/// Accessibility permission; without it, it reports nothing. A selection in a private
/// browser window, or one that may be, is not reported (`PrivateWindows`).
nonisolated final class SelectionStateSource: StateSource {
    static let kind = "selection"

    /// Longer selections are cut here; "Select All" in a long document is not worth its size.
    static let maximumLength = 20_000

    let kinds: Set<String> = [kind]
    let readsScreen = true
    let privateWindows: PrivateWindows
    let recordingSwitch: RecordingSwitch? = .windowText

    private let excluded = Mutex(ExcludedApps.none)

    init(privateWindows: PrivateWindows) {
        self.privateWindows = privateWindows
    }

    func setExcludedApps(_ apps: ExcludedApps) {
        excluded.withLock { $0 = apps }
    }

    struct Value: Codable, Equatable {
        /// The app of the element, which the exclusion of apps decides by.
        var bundleID: String?
        var text: String
        var isTruncated: Bool?
        /// The accessibility role of the element that holds the selection.
        var role: String?
    }

    func read() async -> [StateReading] {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return [] }
        AccessibilityMessaging.prepare()
        let systemWide = AXUIElementCreateSystemWide()
        guard let focused = Self.attribute(kAXFocusedUIElementAttribute, of: systemWide),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return [] }
        let element = focused as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier else { return [] }
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        guard !excluded.withLock({ $0.isExcluded(bundleID) }) else { return [] }
        guard !privateWindows.leavesOut(processID: pid, bundleID: bundleID ?? "", windowID: AccessibilityWindows.number(ofWindowOf: element)) else { return [] }
        let reading = Self.reading(
            text: Self.attribute(kAXSelectedTextAttribute, of: element) as? String,
            role: Self.attribute(kAXRoleAttribute, of: element) as? String,
            subrole: Self.attribute(kAXSubroleAttribute, of: element) as? String,
            bundleID: bundleID
        )
        return reading.map { [$0] } ?? []
    }

    /// The reading for a selection, or `nil` when there is nothing to record: no text
    /// selected, or a password field.
    static func reading(text: String?, role: String?, subrole: String?, bundleID: String?) -> StateReading? {
        guard let text, !text.allSatisfy(\.isWhitespace), subrole != (kAXSecureTextFieldSubrole as String) else { return nil }
        let redacted = SecretRedactor.redact(text)
        let isTruncated = redacted.count > maximumLength
        return StateReading(
            kind: kind,
            value: Value(bundleID: bundleID, text: String(redacted.prefix(maximumLength)), isTruncated: isTruncated ? true : nil, role: role),
            bundleID: bundleID
        )
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
