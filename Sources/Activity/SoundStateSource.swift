/// Reports what sound capture records: each microphone being recorded, and what cannot be
/// recorded and why, so that a stretch without speech does not read as one in which
/// nothing was said.
nonisolated struct SoundStateSource: StateSource {
    /// A span of a microphone whose sound is being recorded. Its identifier is the device's.
    static let recordedMicrophoneKind = "recordedMicrophone"
    /// What the identifier of an `unavailable` span names.
    static let soundIdentifier = "sound"
    static let microphoneIdentifier = "microphone"
    static let systemSoundIdentifier = "systemSound"

    private struct DeviceValue: Encodable {
        let name: String
        let transport: String
    }

    private struct Unavailable: Encodable {
        let reason: String
    }

    /// The kinds that sound capture announces a change of.
    static let announcedKinds: Set<String> = [recordedMicrophoneKind, SpanRecord.unavailableKind]

    let status: SoundCaptureStatusBox
    let kinds: Set<String> = [recordedMicrophoneKind, SpanRecord.unavailableKind]

    func read() async -> [StateReading] {
        let status = status.current
        guard status.isOn else {
            return [StateReading(kind: SpanRecord.unavailableKind, identifier: Self.soundIdentifier, value: Unavailable(reason: "turnedOff"))]
        }
        var readings = status.microphones.map {
            StateReading(kind: Self.recordedMicrophoneKind, identifier: $0.uid, value: DeviceValue(name: $0.name, transport: $0.transport))
        }
        if let since = status.microphonesLeftOutSince {
            // The excluded app is not named: excluded apps do not appear in the log.
            readings.append(StateReading(
                kind: SpanRecord.unavailableKind, identifier: Self.microphoneIdentifier, value: Unavailable(reason: "excludedApp"), began: since
            ))
        } else if status.microphones.isEmpty {
            let reason = status.microphonePermission == .allowed ? "noInputDevice" : "permissionMissing"
            readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: Self.microphoneIdentifier, value: Unavailable(reason: reason)))
        }
        if status.systemSoundPermission != .allowed {
            readings.append(StateReading(
                kind: SpanRecord.unavailableKind, identifier: Self.systemSoundIdentifier, value: Unavailable(reason: "permissionMissing")
            ))
        }
        return readings
    }
}
