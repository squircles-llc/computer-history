/// Reports that the screen is not recorded because capture failed while it was wanted and
/// allowed. The other reasons are kept by their own sources: a pause that the user chose
/// pauses the whole log, a missing permission is reported by `PermissionStateSource`, and
/// displays that sleep by `SessionStateSource`, whose test of sleep is the one capture
/// waits on.
nonisolated struct CaptureStateSource: StateSource {
    private struct Unavailable: Encodable {
        let reason = "captureFailed"
    }

    let state: CaptureStateBox
    let kinds: Set<String> = [SpanRecord.unavailableKind]

    func read() async -> [StateReading] {
        guard state.current == .failed else { return [] }
        return [StateReading(kind: SpanRecord.unavailableKind, identifier: Permission.screenRecording.identifier, value: Unavailable())]
    }
}
