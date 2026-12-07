import AppKit
import ApplicationServices
import Synchronization

/// Reports the text of the window in front, read from its accessibility tree. The text is
/// stored as a reading; the state names it. Needs the Accessibility
/// permission; without it, it reports nothing.
nonisolated final class WindowContentSource: StateSource {
    static let kind = "windowContent"

    let kinds: Set<String> = [kind]

    private struct LastRead {
        var pid: pid_t
        var date: Date
        var duration: TimeInterval
        var reading: StateReading?
    }

    private let reader = WindowContentReader()
    /// Stores a reading and returns its identifier, or `nil` when it cannot.
    private let store: @Sendable (TextReading) async -> Int64?
    private let lastRead = Mutex<LastRead?>(nil)
    private let excludedBundleIDs = Mutex<Set<String>>([])
    /// The processes that were asked to build their tree.
    private let askedProcesses = Mutex<Set<pid_t>>([])

    init(store: @escaping @Sendable (TextReading) async -> Int64?) {
        self.store = store
    }

    /// Apps whose windows are never read.
    func setExcludedBundleIDs(_ bundleIDs: Set<String>) {
        excludedBundleIDs.withLock { $0 = bundleIDs }
    }

    func read() async -> [StateReading] {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return [] }
        let pid = front.processIdentifier
        let bundleID = front.bundleIdentifier ?? ""
        guard !excludedBundleIDs.withLock({ $0.contains(bundleID) }) else { return [] }
        let now = Date()
        if let last = lastRead.withLock({ $0 }), last.pid == pid {
            let sinceInput = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
            let isDue = Self.isDue(sinceLastRead: now.timeIntervalSince(last.date), lastDuration: last.duration, sinceLastInput: sinceInput)
            if !isDue { return last.reading.map { [$0] } ?? [] }
        }
        let isBuildingTree = askToBuildTree(pid)
        let content = reader.read(pid: pid)
        let duration = Date().timeIntervalSince(now)
        var reading: StateReading?
        if let content, !content.lines.isEmpty {
            if let identifier = await store(TextReading(windowLines: content.lines, redactingWith: SecretRedactor.redact)) {
                reading = StateReading(
                    kind: Self.kind,
                    value: WindowContentValue(
                        bundleID: bundleID, reading: identifier, elementCount: content.elementCount,
                        isTruncated: content.isTruncated ? true : nil
                    ),
                    bundleID: bundleID
                )
            }
        }
        // An app that was just asked to build its tree has not built it yet: what was read
        // stands until the next read, which is not made to wait.
        lastRead.withLock { $0 = LastRead(pid: pid, date: isBuildingTree ? .distantPast : now, duration: duration, reading: reading) }
        return reading.map { [$0] } ?? []
    }

    /// Apps made with Electron do not build the accessibility tree of their content until
    /// an assistive app asks for it with this attribute. Other apps do not have the
    /// attribute and refuse it. Returns whether the app took it, the first time it is asked.
    private func askToBuildTree(_ pid: pid_t) -> Bool {
        guard !askedProcesses.withLock({ $0.contains(pid) }) else { return false }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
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
