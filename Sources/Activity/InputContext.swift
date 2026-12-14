import AppKit
import Carbon

/// What `InputEventRecorder` asks about the Mac when the user does something. The app runs
/// with `real(reader:)`, which asks the system and, through its accessibility process, the
/// other apps; a test gives its own.
nonisolated struct InputContext: Sendable {
    /// The app in front, which an event belongs to. It is asked for in the turn of the main
    /// thread that receives the event, so no other app has come to the front since.
    var frontBundleID: @MainActor @Sendable () -> String?
    /// The app of a running process, by its bundle identifier.
    var bundleID: @Sendable (pid_t) -> String?
    /// Whether what is typed now is a secret: the system's secure input is on, or a
    /// password field has the keyboard. `unanswered` when that cannot be told, because the
    /// accessibility process did not answer: what may be a secret is then not kept.
    var isSecureEntry: @Sendable () async -> Asked<Bool>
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
    ///   - isSecureInputOn: Whether the system's secure input is on. The system's function
    ///     is not safe to call from several threads at once, so it is called on the main actor.
    ///   - excludedProcesses: The processes that run now of the apps given.
    static func real(
        reader: AccessibilityReader, isAccessibilityAllowed: @escaping @Sendable () -> Bool = { Permission.isAccessibilityAllowed },
        isSecureInputOn: @escaping @Sendable () async -> Bool = { await MainActor.run { IsSecureEventInputEnabled() } },
        excludedProcesses: @escaping @Sendable (ExcludedApps) async -> [pid_t] = InputContext.excludedProcesses
    ) -> InputContext {
        InputContext(
            frontBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            bundleID: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
            isSecureEntry: {
                if await isSecureInputOn() { return .answered(true) }
                // Without the permission no app can be asked, and nothing is known of a field.
                guard isAccessibilityAllowed() else { return .answered(false) }
                // No process is named as excluded, so the answer is the element.
                guard case .answered(.value(let focus)) = await reader.focus(readsSelection: false) else { return .unanswered }
                return .answered(focus?.isPasswordField ?? false)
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
