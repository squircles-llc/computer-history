import AppKit
import Carbon
import Synchronization

/// Reports the text selected in the element that has keyboard focus. Needs the
/// Accessibility permission; without it, it reports nothing.
nonisolated final class SelectionStateSource: StateSource {
    static let kind = "selection"

    /// Longer selections are cut here; "Select All" in a long document is not worth its size.
    static let maximumLength = 20_000

    let kinds: Set<String> = [kind]
    let readsScreen = true
    let recordingSwitch: RecordingSwitch? = .windowText

    /// Asks which element has the keyboard and what is selected in it.
    private let reader: AccessibilityReader
    /// The processes that run now of the apps given.
    private let excludedProcesses: @Sendable (ExcludedApps) async -> [pid_t]
    private let excluded = Mutex(ExcludedApps.none)

    init(reader: AccessibilityReader, excludedProcesses: @escaping @Sendable (ExcludedApps) async -> [pid_t] = InputContext.excludedProcesses) {
        self.reader = reader
        self.excludedProcesses = excludedProcesses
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
        // The system's function for secure input is not safe to call from several threads at once.
        guard Permission.isAccessibilityAllowed, !(await MainActor.run(body: { IsSecureEventInputEnabled() })) else { return [] }
        // One question gives the element and what is selected in it, so both are of one
        // app. The accessibility process is told which processes are of excluded apps and
        // reads nothing that is selected in them, nor in this app.
        let processes = await excludedProcesses(excluded.withLock { $0 })
        guard case .answered(.value(let focus?)) = await reader.focus(readsSelection: true, excluding: processes), isRead(focus) else { return [] }
        let reading = Self.reading(
            text: focus.selection, isCut: focus.isSelectionCut, role: focus.role, subrole: focus.subrole, bundleID: Self.bundleID(of: focus)
        )
        return reading.map { [$0] } ?? []
    }

    /// Whether the selection of the element that has the keyboard is recorded: it is not
    /// an excluded app's, also when its process began after the question was put. The
    /// accessibility process itself answers nothing of this app's elements.
    private func isRead(_ focus: AccessibilityFocus) -> Bool {
        !excluded.withLock { $0.isExcluded(Self.bundleID(of: focus)) }
    }

    private static func bundleID(of focus: AccessibilityFocus) -> String? {
        focus.process.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    /// The reading for a selection, or `nil` when there is nothing to record: no text
    /// selected, or a password field.
    /// - Parameter isCut: Whether the selection was longer than `text`.
    static func reading(text: String?, isCut: Bool = false, role: String?, subrole: String?, bundleID: String?) -> StateReading? {
        guard let text, !text.allSatisfy(\.isWhitespace), subrole != AccessibilityFocus.secureTextFieldSubrole else { return nil }
        // Secrets are replaced in the whole text and then it is cut. A selection that came
        // cut already is treated so that no start of a secret is left at its end.
        let redacted = isCut ? SecretRedactor.redactCut(text) : SecretRedactor.redact(text)
        let isTruncated = isCut || redacted.count > maximumLength
        return StateReading(
            kind: kind,
            value: Value(bundleID: bundleID, text: String(redacted.prefix(maximumLength)), isTruncated: isTruncated ? true : nil, role: role),
            bundleID: bundleID
        )
    }
}
