/// Reports what sound capture records: each microphone being recorded, and what cannot be
/// recorded and why, so that a stretch without speech does not read as one in which
/// nothing was said.
nonisolated enum SoundStateSource {
    /// A span of a microphone whose sound is being recorded. Its identifier is the device's.
    static let recordedMicrophoneKind = "recordedMicrophone"
    /// What the identifier of an `unavailable` span names.
    static let soundIdentifier = "sound"
    /// Why a microphone is not recorded while an excluded app uses one.
    static let excludedAppReason = "excludedApp"
    /// The symbol of recorded sound, the Mac's and the microphones', wherever its name is shown
    /// with one; a symbol with layers, so that it is drawn as the others are.
    static let symbolName = "waveform.and.mic"

    private struct DeviceValue: Encodable {
        let name: String
        let transport: String
    }

    private struct Unavailable: Encodable {
        let reason: String?

        /// A check with no answer gives no reason. With permission, only a device check
        /// or an attempt to start recording can establish that the input is unavailable.
        static func input(_ permission: PermissionState, whenAllowed reason: String?) -> Unavailable? {
            switch permission {
            case .unknown: Unavailable(reason: nil)
            case .allowed: reason.map { Unavailable(reason: $0) }
            default: Unavailable(reason: "permissionMissing")
            }
        }
    }

    /// The kinds that sound capture announces a change of.
    static let announcedKinds: Set<String> = [recordedMicrophoneKind, SpanRecord.unavailableKind]

    static func readings(for status: SoundCaptureStatus) -> [StateReading] {
        guard status.isOn else {
            return [StateReading(kind: SpanRecord.unavailableKind, identifier: Self.soundIdentifier, value: Unavailable(reason: "turnedOff"))]
        }
        guard status.storage == .storing else {
            return [StateReading(kind: SpanRecord.unavailableKind, identifier: Self.soundIdentifier, value: Unavailable(reason: "captureFailed"))]
        }
        var readings = status.microphones.map {
            StateReading(kind: Self.recordedMicrophoneKind, identifier: $0.uid, value: DeviceValue(name: $0.name, transport: $0.transport))
        }
        if let since = status.microphonesLeftOutSince {
            // The excluded app is not named: excluded apps do not appear in the log.
            readings.append(StateReading(
                kind: SpanRecord.unavailableKind, identifier: Permission.microphone.identifier, value: Unavailable(reason: Self.excludedAppReason), began: since
            ))
        } else if status.microphones.isEmpty {
            let reason = status.hasMicrophone.map { $0 ? "captureFailed" : "noInputDevice" }
            if let unavailable = Unavailable.input(status.microphonePermission, whenAllowed: reason) {
                readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: Permission.microphone.identifier, value: unavailable))
            }
        }
        if let unavailable = Unavailable.input(status.systemSoundPermission, whenAllowed: status.isTappingMacSound ? nil : "captureFailed") {
            readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: Permission.systemAudio.identifier, value: unavailable))
        }
        return readings
    }
}
