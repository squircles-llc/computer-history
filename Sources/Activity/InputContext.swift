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
    /// The processes that run now of the apps that are not recorded. It is asked for in
    /// the turn of the main thread that receives an event, and given with the questions
    /// about the event.
    var excludedProcesses: @MainActor @Sendable (ExcludedApps) -> [pid_t]
    /// Where the keys go now: whether a password field has the keyboard, and the app of
    /// the element that has it. `excluded` when that element is known to be of one
    /// of the processes given, or of this app: nothing is read of it. `unanswered` when it
    /// cannot be told, because the accessibility process did not answer, a request of
    /// its failed, or the app may not use the Accessibility API: what may be a secret is
    /// then not kept.
    ///
    /// The question is put before this returns, in the turn of the main thread that
    /// receives the key, and it does not wait there; the answer is waited for when the
    /// key's turn has come. The second value tells whether an answer that arrives now
    /// arrives too late: the question has it before it is put, and an answer is judged
    /// by it at the moment it arrives. The answer arrives complete: the accessibility
    /// process names the app of the element in the reading of the element, and nothing
    /// is looked up here.
    var keyboard: @MainActor @Sendable ([pid_t], @escaping @Sendable () -> Bool) -> Pending<Excludable<KeyboardTarget>>
    /// What is under a point of the screen, in global display coordinates. `excluded` when
    /// it is known to be of one of the processes given, which are not recorded: nothing
    /// is read of it then. `unanswered` when it cannot be told, because nothing was found
    /// there, the request for it failed, the accessibility process did not answer or the
    /// app may not use the Accessibility API: the press is then of no known app. Asked as
    /// `keyboard` is.
    var element: @MainActor @Sendable (CGPoint, [pid_t], @escaping @Sendable () -> Bool) -> Pending<Excludable<InputElement>>

    /// The processes that run now of the apps that are not recorded.
    static let excludedProcesses: @MainActor @Sendable (ExcludedApps) -> [pid_t] = { apps in
        guard apps != .none else { return [] }
        return NSWorkspace.shared.runningApplications.filter { apps.isExcluded($0.bundleIdentifier) }.map(\.processIdentifier)
    }

    /// The Mac itself, with other apps asked through `reader`.
    /// - Parameters:
    ///   - isAccessibilityAllowed: Whether the system lets the app use the Accessibility API.
    ///   - isSecureInputOn: Whether the system's secure input is on.
    ///   - excludedProcesses: The processes that run now of the apps given.
    static func real(
        reader: AccessibilityReader, isAccessibilityAllowed: @escaping @Sendable () -> Bool = { Permission.isAccessibilityAllowed },
        isSecureInputOn: @escaping @MainActor @Sendable () -> Bool = { IsSecureEventInputEnabled() },
        excludedProcesses: @escaping @MainActor @Sendable (ExcludedApps) -> [pid_t] = InputContext.excludedProcesses
    ) -> InputContext {
        InputContext(
            frontBundleID: {
                let front = NSWorkspace.shared.frontmostApplication
                return front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front?.bundleIdentifier
            },
            isSecureInputOn: isSecureInputOn,
            excludedProcesses: excludedProcesses,
            keyboard: { excluded, isLate in
                // Without the permission no app can be asked, and nothing is known of a field.
                guard isAccessibilityAllowed() else { return Pending(.unanswered) }
                return Pending(refusing: isLate) { give in
                    reader.askFocus(readsSelection: false, excluding: excluded) { answer in
                        switch answer {
                        case .unanswered: give(.unanswered)
                        case .answered(.excluded): give(.answered(.excluded))
                        case .answered(.value(nil)): give(.answered(.value(KeyboardTarget())))
                        // An element whose app could not be read is not known to be of
                        // any app: that is no answer.
                        case .answered(.value(let focus?)) where focus.application == .unknown: give(.unanswered)
                        case .answered(.value(let focus?)):
                            give(.answered(.value(KeyboardTarget(isSecret: focus.isPasswordField, hasElement: true, bundleID: focus.application.bundleID))))
                        }
                    }
                }
            },
            element: { location, excluded, isLate in
                guard isAccessibilityAllowed() else { return Pending(.unanswered) }
                // The accessibility process is told which processes it reads nothing of,
                // so no name of an excluded app's element is read or sent.
                return Pending(refusing: isLate) { give in
                    reader.askElement(at: location, excluding: excluded) { answer in
                        switch answer {
                        case .unanswered: give(.unanswered)
                        case .answered(.excluded): give(.answered(.excluded))
                        case .answered(.value(let element)) where element.application == .unknown: give(.unanswered)
                        case .answered(.value(let element)):
                            give(.answered(.value(InputElement(
                                role: element.role, subrole: element.subrole, title: element.title, identifier: element.identifier,
                                bundleID: element.application.bundleID, applicationName: element.application.name, window: element.window
                            ))))
                        }
                    }
                }
            }
        )
    }
}
