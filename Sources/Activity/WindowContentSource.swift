import AppKit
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
        /// The window read and the page it showed: a reading stands only for its own.
        var window: AccessibilityWindow?
        /// Whether the window was read out of turn because it went on to another page.
        var isOutOfTurn: Bool
        /// When the window was first read with a document that can still have been loading
        /// at this read, in the time the Mac was awake.
        var newDocumentUptime: TimeInterval?
        /// When the read began, in the time the Mac was awake (`systemUptime`), and how
        /// long it took in that time. A read that the Mac slept through did not make its
        /// app work for as long as the sleep.
        var uptime: TimeInterval
        var duration: TimeInterval
        var reading: StateReading?
    }

    /// Asks an app for the text of its focused window.
    private let reader: AccessibilityReader
    /// The last read, and the number of the uninterrupted observation it is of: each change
    /// of excluded apps and each pause begins another. Only a read that was answered is kept.
    private let state = Mutex<(observation: Int, lastRead: LastRead?)>((0, nil))
    private let excludedApps = Mutex(ExcludedApps.none)
    /// The processes that were asked to build their tree (`TreeRequest`).
    private let askedProcesses = Mutex<Set<pid_t>>([])

    init(reader: AccessibilityReader) {
        self.reader = reader
    }

    /// Apps whose windows are never read.
    func setExcludedApps(_ apps: ExcludedApps) {
        excludedApps.withLock { $0 = apps }
        stopListening()
    }

    private func forgetLastRead() {
        state.withLock { $0.lastRead = nil }
    }

    func stopListening() {
        // A window can keep its number and title while its contents change during a pause.
        state.withLock { $0 = ($0.observation + 1, nil) }
    }

    func read() async -> [StateReading] {
        // What was read while the app could ask does not stand for a time when it cannot.
        guard Permission.isAccessibilityAllowed else {
            forgetLastRead()
            return []
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return [] }
        let pid = front.processIdentifier
        let bundleID = front.bundleIdentifier ?? ""
        guard !excludedApps.withLock({ $0.isExcluded(bundleID) }) else { return [] }
        let now = ProcessInfo.processInfo.systemUptime
        let (observation, last) = state.withLock { ($0.observation, $0.lastRead) }
        // A reading stands only for its own window, so nothing is known while no window is
        // told, and what was read before does not stand for what cannot be read now.
        guard case .answered(let window) = await reader.focusedWindow(of: pid) else {
            forgetLastRead()
            return []
        }
        var isOutOfTurn = false, newDocumentUptime: TimeInterval?
        if let last, last.pid == pid, last.window?.id == window?.id {
            let sinceInput = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
            var showsOtherPage = false, isOfNewDocument = false
            if let window, let earlier = last.window {
                showsOtherPage = window.showsOtherPage(than: earlier)
                isOfNewDocument = showsOtherPage && window.showsOtherDocument(than: earlier)
            }
            let isDue = Self.isDue(
                sinceLastRead: now - last.uptime, lastDuration: last.duration, sinceLastInput: sinceInput,
                isKnownToChange: isOfNewDocument || last.newDocumentUptime != nil
            )
            newDocumentUptime = Self.newDocumentUptime(isOfNewDocument: isOfNewDocument, earlier: last.newDocumentUptime, now: now)
            if showsOtherPage {
                // The text of the page before is not on screen any more. Reading a new page
                // at once is allowed once in the time that a slow app is to be left alone.
                isOutOfTurn = !isDue
                if !isDue, last.isOutOfTurn { return [] }
            } else if !isDue {
                return last.reading.map { [$0] } ?? []
            }
        }
        let asksForTree = !askedProcesses.withLock { $0.contains(pid) }
        // A read that had no answer is no reading, and is made again at the next read.
        guard case .answered(let (content, tree)) = await reader.windowContent(of: pid, asksForTree: asksForTree) else {
            forgetLastRead()
            return []
        }
        // An app that is still starting does not answer yet; it is asked again next time.
        if let tree, tree != .unanswered {
            askedProcesses.withLock { asked in
                if asked.count > 500 { asked = [] }
                asked.insert(pid)
            }
        }
        let isBuildingTree = tree == .taken
        let duration = ProcessInfo.processInfo.systemUptime - now
        var reading: StateReading?
        if var content, !content.lines.isEmpty {
            // Secrets are replaced in whole lines. A last line that came cut is treated so
            // that no start of a secret is left at its end.
            if content.isLastLineCut, let last = content.lines.popLast() { content.lines.append(SecretRedactor.redactCut(last)) }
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
        let read = LastRead(
            pid: pid, window: window, isOutOfTurn: isOutOfTurn, newDocumentUptime: newDocumentUptime, uptime: isBuildingTree ? -.infinity : now, duration: duration, reading: reading
        )
        // What was read across an exclusion or a pause is of the observation before it.
        state.withLock { state in
            if state.observation == observation { state.lastRead = read }
        }
        return reading.map { [$0] } ?? []
    }

    /// Whether the window should be read again. The app that is read pays for the read, so
    /// one that answers slowly is asked less often, and a window is not read again while
    /// nobody touches the Mac, except now and then for what changes by itself.
    /// - Parameter isKnownToChange: The window went on to another document, or did so shortly
    ///   before it was last read, so that the document can still have been loading. That is
    ///   reason enough, also while nobody touches the Mac.
    static func isDue(
        sinceLastRead: TimeInterval, lastDuration: TimeInterval, sinceLastInput: TimeInterval, isKnownToChange: Bool = false
    ) -> Bool {
        guard sinceLastRead >= lastDuration * 40 else { return false }
        return isKnownToChange || sinceLastInput <= sinceLastRead || sinceLastRead >= 30
    }

    /// How long a document can take to load, or to be filled in by its own script. A page
    /// is read again until it was read once after that time.
    static let loadingTime: TimeInterval = 5

    /// When the document that is read now was first read, if it can still be loading.
    /// - Parameter earlier: The same of the read before.
    static func newDocumentUptime(isOfNewDocument: Bool, earlier: TimeInterval?, now: TimeInterval) -> TimeInterval? {
        if isOfNewDocument { return now }
        return earlier.flatMap { now - $0 < loadingTime ? $0 : nil }
    }
}
