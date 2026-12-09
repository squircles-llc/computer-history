import Foundation

/// Reports what cannot be recorded because the user has not given a permission. Each is
/// a span of the kind that says a source was not available, so that a stretch without,
/// say, typed text reads as "not allowed to see" and not as "nothing was typed". The
/// permissions for sound are reported by `SoundStateSource`, which knows whether sound is
/// wanted at all.
nonisolated struct PermissionStateSource: StateSource {
    private struct Value: Encodable {
        let reason = "permissionMissing"
    }

    let kinds: Set<String> = [SpanRecord.unavailableKind]

    func read() async -> [StateReading] {
        Permission.allCases.filter { !$0.isForSound && !$0.isGranted }.map {
            StateReading(kind: SpanRecord.unavailableKind, identifier: $0.identifier, value: Value())
        }
    }
}
