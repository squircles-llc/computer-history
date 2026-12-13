import Foundation

/// Reports what cannot be recorded because the user has not given a permission. Each is
/// a span of the kind that says a source was not available, so that a stretch without,
/// say, typed text reads as "not allowed to see" and not as "nothing was typed". The
/// permissions for sound are reported by `SoundStateSource`, which knows whether sound is
/// wanted at all. What the app reads of what the system keeps is not reported: macOS
/// keeps its records of the user's devices for weeks or more, and they are read when the
/// permission is given, and the contacts are read only when people are shown, so a stretch
/// without either permission lost nothing. Nor are notifications: nothing is recorded with
/// them.
nonisolated struct PermissionStateSource: StateSource {
    private struct Value: Encodable {
        let reason: String?
    }

    /// Whether a permission is given, as the monitor last asked.
    let state: @Sendable (Permission) -> PermissionState
    let kinds: Set<String> = [SpanRecord.unavailableKind]

    func read() async -> [StateReading] {
        Permission.allCases.compactMap { permission in
            guard !permission.isForSound, permission.isForRecording else { return nil }
            let answer = state(permission)
            guard !answer.isGranted else { return nil }
            return StateReading(
                kind: SpanRecord.unavailableKind, identifier: permission.identifier,
                value: Value(reason: answer == .unknown ? nil : "permissionMissing")
            )
        }
    }
}
