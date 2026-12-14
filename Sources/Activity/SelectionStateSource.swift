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
    private let isAccessibilityAllowed: @Sendable () -> Bool
    /// Whether the system's secure input is on. The system's function for it is not safe
    /// to call from several threads at once, so it is asked on the main thread, as the
    /// recorder of input asks it.
    private let isSecureInputOn: @MainActor @Sendable () -> Bool
    /// The processes that run now of the apps given.
    private let excludedProcesses: @Sendable (ExcludedApps) async -> [pid_t]
    private let excluded = Mutex(ExcludedApps.none)

    /// - Parameters:
    ///   - isAccessibilityAllowed: Whether the system lets the app use the Accessibility API.
    ///   - isSecureInputOn: Whether the system's secure input is on.
    ///   - excludedProcesses: The processes that run now of the apps given.
    init(
        reader: AccessibilityReader, isAccessibilityAllowed: @escaping @Sendable () -> Bool = { Permission.isAccessibilityAllowed },
        isSecureInputOn: @escaping @MainActor @Sendable () -> Bool = { IsSecureEventInputEnabled() },
        excludedProcesses: @escaping @Sendable (ExcludedApps) async -> [pid_t] = InputContext.excludedProcesses
    ) {
        self.reader = reader
        self.isAccessibilityAllowed = isAccessibilityAllowed
        self.isSecureInputOn = isSecureInputOn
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
        guard isAccessibilityAllowed(), !(await isSecureInputOn()) else { return [] }
        // One question gives the element and what is selected in it, so both are of one
        // app. The accessibility process is told which processes are of excluded apps and
        // reads nothing that is selected in them, nor in this app.
        let processes = await excludedProcesses(excluded.withLock { $0 })
        guard case .answered(.value(let focus?)) = await reader.focus(readsSelection: true, excluding: processes), isRead(focus) else { return [] }
        // The answer can come long after the question: the accessibility process reads
        // one thing at a time. Secure input that came on meanwhile tells that the keyboard
        // went to a field that takes a secret, which need not say that it is a password
        // field. What was read may be selected in that field, so it is not kept.
        guard !(await isSecureInputOn()) else { return [] }
        let reading = Self.reading(
            text: focus.selection, isCut: focus.isSelectionCut, role: focus.role, subrole: focus.subrole, bundleID: focus.application.bundleID
        )
        return reading.map { [$0] } ?? []
    }

    /// Whether the selection of the element that has the keyboard is recorded: it is not
    /// an excluded app's, also when its process began after the question was put. The
    /// accessibility process itself answers nothing of this app's elements.
    private func isRead(_ focus: AccessibilityFocus) -> Bool {
        !excluded.withLock { $0.isExcluded(focus.application.bundleID) }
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
