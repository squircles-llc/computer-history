import CoreAudio

/// A device that can be recorded as a microphone, as Core Audio names it.
nonisolated struct MicrophoneDevice: Sendable, Hashable {
    let id: AudioDeviceID
    /// The device's unique identifier, which stays the same across launches.
    let uid: String
    let name: String
    /// How it is connected, as Core Audio's four-character code: built in, USB, Bluetooth.
    let transport: String

    /// The device, when it exists and has an input other than an aggregate of other devices.
    init?(id: AudioDeviceID) {
        guard id != kAudioObjectUnknown,
              !AudioObjectProperty.values(of: id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput, as: AudioStreamID.self).isEmpty,
              let uid = AudioObjectProperty.string(of: id, kAudioDevicePropertyDeviceUID) else { return nil }
        let transport = AudioObjectProperty.values(of: id, kAudioDevicePropertyTransportType, as: UInt32.self).first ?? 0
        guard transport != kAudioDeviceTransportTypeAggregate else { return nil }
        self.id = id
        self.uid = uid
        name = AudioObjectProperty.string(of: id, kAudioObjectPropertyName) ?? ""
        self.transport = AudioObjectProperty.fourCharacters(transport)
    }

    init(id: AudioDeviceID, uid: String, name: String, transport: String) {
        self.id = id
        self.uid = uid
        self.name = name
        self.transport = transport
    }
}
