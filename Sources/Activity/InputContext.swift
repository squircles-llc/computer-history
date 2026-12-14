import AppKit
import Carbon

/// What `InputEventRecorder` asks about the Mac when the user does something. The app runs
/// with `real(reader:)`, which asks the system and, through its accessibility process, the
/// other apps; a test gives its own.
nonisolated struct InputContext: Sendable {
    /// The app in front, which an event belongs to when nothing else names its app; `nil`
    /// when none is known, and when it is this app, whose own input is no part of the
    /// record. It is asked for in the turn of the main thread that receives the event, so
    /// no other app has come to the front since.
    var frontBundleID: @MainActor @Sendable () -> String?
    /// Whether the system's secure input is on: what is typed is then a secret. It is
    /// asked for each key in the turn of the main thread that receives it. The system's
    /// function is not safe to call from several threads at once.
    var isSecureInputOn: @MainActor @Sendable () -> Bool
    /// Where the keys go now: whether a password field has the keyboard, and the app of
    /// the element that has it. `excluded` when that element is known to be of one
    /// of the apps given, or of this app: nothing is read of it. `unanswered` when it
    /// cannot be told, because the accessibility process did not answer, a request of
    /// its failed, or the app may not use the Accessibility API: what may be a secret is
    /// then not kept.
    var keyboard: @Sendable (ExcludedApps) async -> Asked<Excludable<KeyboardTarget>>
    /// What is under a point of the screen, in global display coordinates; `nil` when
    /// nothing is known of it, also because the accessibility process did not answer. A
    /// press is recorded all the same, as the press of the app in front. `excluded` when
    /// it is known to be of one of the apps given, which are not recorded: nothing is
    /// read of it then.
    var element: @Sendable (CGPoint, ExcludedApps) async -> Excludable<InputElement?>

    /// The processes that run now of the apps that are not recorded.
    static let excludedProcesses: @Sendable (ExcludedApps) async -> [pid_t] = { apps in
        guard apps != .none else { return [] }
        return await MainActor.run {
            NSWorkspace.shared.runningApplications.filter { apps.isExcluded($0.bundleIdentifier) }.map(\.processIdentifier)
        }
    }

    /// The Mac itself, with other apps asked through `reader`.
    /// - Parameters:
    ///   - isAccessibilityAllowed: Whether the system lets the app use the Accessibility API.
    ///   - isSecureInputOn: Whether the system's secure input is on.
    ///   - excludedProcesses: The processes that run now of the apps given.
    static func real(
        reader: AccessibilityReader, isAccessibilityAllowed: @escaping @Sendable () -> Bool = { Permission.isAccessibilityAllowed },
        isSecureInputOn: @escaping @MainActor @Sendable () -> Bool = { IsSecureEventInputEnabled() },
        excludedProcesses: @escaping @Sendable (ExcludedApps) async -> [pid_t] = InputContext.excludedProcesses
    ) -> InputContext {
        InputContext(
            frontBundleID: {
                let front = NSWorkspace.shared.frontmostApplication
                return front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front?.bundleIdentifier
            },
            isSecureInputOn: isSecureInputOn,
            keyboard: { excluded in
                // Without the permission no app can be asked, and nothing is known of a field.
                guard isAccessibilityAllowed() else { return .unanswered }
                switch await reader.focus(readsSelection: false, excluding: await excludedProcesses(excluded)) {
                case .unanswered: return .unanswered
                case .answered(.excluded): return .answered(.excluded)
                case .answered(.value(nil)): return .answered(.value(KeyboardTarget()))
                case .answered(.value(let focus?)):
                    let bundleID = focus.process.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
                    return .answered(.value(KeyboardTarget(isSecret: focus.isPasswordField, hasElement: true, bundleID: bundleID)))
                }
            },
            element: { location, excluded in
                guard isAccessibilityAllowed() else { return .value(nil) }
                // The accessibility process is told which processes it reads nothing of,
                // so no name of an excluded app's element is read or sent.
                switch await reader.element(at: location, excluding: await excludedProcesses(excluded)) {
                case .unanswered: return .value(nil)
                case .answered(.excluded): return .excluded
                case .answered(.value(let found)):
                    return .value(found.map { element in
                        let application = element.process.flatMap { NSRunningApplication(processIdentifier: $0) }
                        return InputElement(
                            role: element.role, subrole: element.subrole, title: element.title, identifier: element.identifier,
                            bundleID: application?.bundleIdentifier, applicationName: application?.localizedName, window: element.window
                        )
                    })
                }
            }
        )
    }
}
