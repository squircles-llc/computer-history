import CoreGraphics
@testable import App

extension InputContext {
    /// The process a test's context gives as the one of the apps that are excluded.
    static let testExcludedProcess: pid_t = 77

    /// A context whose answers a test gives. Each is taken when the question is put, in
    /// the turn that receives the event, so a test that changes what it answers between
    /// two events knows which answer each event has.
    static func answering(
        frontBundleID: @escaping @MainActor @Sendable () -> String?, isSecureInputOn: @escaping @MainActor @Sendable () -> Bool = { false },
        keyboard: @escaping @Sendable ([pid_t]) -> Asked<Excludable<KeyboardTarget>> = { _ in .answered(.value(KeyboardTarget())) },
        element: @escaping @Sendable (CGPoint, [pid_t]) -> Excludable<InputElement?> = { _, _ in .value(nil) }
    ) -> InputContext {
        InputContext(
            frontBundleID: frontBundleID, isSecureInputOn: isSecureInputOn, excludedProcesses: { $0 == .none ? [] : [testExcludedProcess] },
            keyboard: { Pending(keyboard($0)) }, element: { Pending(.answered(element($0, $1))) }
        )
    }
}
