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
        let reason = "permissionMissing"
    }

    /// Whether a permission is given, as the monitor last asked.
    let isGranted: @Sendable (Permission) -> Bool
    let kinds: Set<String> = [SpanRecord.unavailableKind]

    func read() async -> [StateReading] {
        Permission.allCases.filter { !$0.isForSound && $0.isForRecording && !isGranted($0) }.map {
            StateReading(kind: SpanRecord.unavailableKind, identifier: $0.identifier, value: Value())
        }
    }
}
