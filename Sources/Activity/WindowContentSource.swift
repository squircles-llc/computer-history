import AppKit
import ApplicationServices
import Synchronization

/// Reports the text of the window in front, read from its accessibility tree. The text is
/// stored as blocks, each kept once; the state names the blocks. Needs the Accessibility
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
    /// Stores blocks of text and returns their identifiers, or `nil` when it cannot.
    private let store: @Sendable ([String]) async -> [Int64]?
    private let lastRead = Mutex<LastRead?>(nil)
    private let excludedBundleIDs = Mutex<Set<String>>([])

    init(store: @escaping @Sendable ([String]) async -> [Int64]?) {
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
        let content = reader.read(pid: pid)
        let duration = Date().timeIntervalSince(now)
        var reading: StateReading?
        if let content, !content.lines.isEmpty {
            let blocks = TextBlocks.split(content.lines).map(SecretRedactor.redact)
            if let identifiers = await store(blocks) {
                reading = StateReading(
                    kind: Self.kind,
                    value: WindowContentValue(
                        bundleID: bundleID, blocks: identifiers, elementCount: content.elementCount,
                        isTruncated: content.isTruncated ? true : nil
                    ),
                    bundleID: bundleID
                )
            }
        }
        lastRead.withLock { $0 = LastRead(pid: pid, date: now, duration: duration, reading: reading) }
        return reading.map { [$0] } ?? []
    }

    /// Whether the window should be read again. The app that is read pays for the read, so
    /// one that answers slowly is asked less often, and a window is not read again while
    /// nobody touches the Mac, except now and then for what changes by itself.
    static func isDue(sinceLastRead: TimeInterval, lastDuration: TimeInterval, sinceLastInput: TimeInterval) -> Bool {
        guard sinceLastRead >= lastDuration * 40 else { return false }
        return sinceLastInput <= sinceLastRead || sinceLastRead >= 30
    }
}
