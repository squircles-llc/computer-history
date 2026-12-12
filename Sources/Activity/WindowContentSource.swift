import AppKit
import ApplicationServices
import Synchronization

/// Reports the text of the window in front, read from its accessibility tree. The state
/// holds the text as a reading, which the library stores with the span. Needs the
/// Accessibility permission; without it, it reports nothing.
nonisolated final class WindowContentSource: StateSource {
    static let kind = "windowContent"

    let kinds: Set<String> = [kind]
    let readsScreen = true
    let recordingSwitch: RecordingSwitch? = .windowText

    private struct LastRead {
        var pid: pid_t
        /// The window read, by the hash of its accessibility element, which an equal element
        /// shares: a reading stands only for its own window.
        var window: CFHashCode?
        var date: Date
        var duration: TimeInterval
        var reading: StateReading?
    }

    private let reader = WindowContentReader()
    private let lastRead = Mutex<LastRead?>(nil)
    private let excludedApps = Mutex(ExcludedApps.none)
    /// The processes that were asked to build their tree.
    private let askedProcesses = Mutex<Set<pid_t>>([])

    /// Apps whose windows are never read.
    func setExcludedApps(_ apps: ExcludedApps) {
        excludedApps.withLock { $0 = apps }
        lastRead.withLock { $0 = nil }
    }

    func stopListening() {
        // A window can keep its number and title while its contents change during a pause.
        lastRead.withLock { $0 = nil }
    }

    /// The hash of the focused window's accessibility element of a process.
    private static func focusedWindow(of pid: pid_t) -> CFHashCode? {
        AccessibilityMessaging.prepare()
        var window: AnyObject?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window else { return nil }
        return CFHash(window)
    }

    func read() async -> [StateReading] {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return [] }
        let pid = front.processIdentifier
        let bundleID = front.bundleIdentifier ?? ""
        guard !excludedApps.withLock({ $0.isExcluded(bundleID) }) else { return [] }
        let now = Date()
        let window = Self.focusedWindow(of: pid)
        if let last = lastRead.withLock({ $0 }), last.pid == pid, last.window == window {
            let sinceInput = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
            let isDue = Self.isDue(sinceLastRead: now.timeIntervalSince(last.date), lastDuration: last.duration, sinceLastInput: sinceInput)
            if !isDue { return last.reading.map { [$0] } ?? [] }
        }
        let isBuildingTree = askToBuildTree(pid)
        let content = reader.read(pid: pid)
        let duration = Date().timeIntervalSince(now)
        var reading: StateReading?
        if let content, !content.lines.isEmpty {
            reading = StateReading(
                kind: Self.kind,
                value: WindowContentValue(
                    bundleID: bundleID, reading: nil, elementCount: content.elementCount, isTruncated: content.isTruncated ? true : nil
                ),
                bundleID: bundleID, text: TextReading(windowLines: content.lines, redactingWith: SecretRedactor.redact)
            )
        }
        // An app that was just asked to build its tree has not built it yet: what was read
        // stands until the next read, which is not made to wait.
        lastRead.withLock { $0 = LastRead(pid: pid, window: window, date: isBuildingTree ? .distantPast : now, duration: duration, reading: reading) }
        return reading.map { [$0] } ?? []
    }

    /// Apps made with Electron do not build the accessibility tree of their content until
    /// an assistive app asks for it with this attribute. Other apps do not have the
    /// attribute and refuse it. Returns whether the app took it, the first time it is asked.
    private func askToBuildTree(_ pid: pid_t) -> Bool {
        guard !askedProcesses.withLock({ $0.contains(pid) }) else { return false }
        let application = AXUIElementCreateApplication(pid)
        let result = AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // An app that is still starting does not answer yet; it is asked again next time.
        guard result != .cannotComplete else { return false }
        askedProcesses.withLock { asked in
            if asked.count > 500 { asked = [] }
            asked.insert(pid)
        }
        return result == .success
    }

    /// Whether the window should be read again. The app that is read pays for the read, so
    /// one that answers slowly is asked less often, and a window is not read again while
    /// nobody touches the Mac, except now and then for what changes by itself.
    static func isDue(sinceLastRead: TimeInterval, lastDuration: TimeInterval, sinceLastInput: TimeInterval) -> Bool {
        guard sinceLastRead >= lastDuration * 40 else { return false }
        return sinceLastInput <= sinceLastRead || sinceLastRead >= 30
    }
}
