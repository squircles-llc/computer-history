import CoreAudio
import Foundation

/// Chooses the microphones to record. While other apps have microphones open, those are
/// recorded, all of them: a microphone an app already has open is opened again at no cost,
/// and its sound is what the call or the recording app hears. While no app has one open,
/// the input the Mac is set to use is recorded. With neither there is no microphone.
nonisolated enum MicrophoneChoice {
    static func choose(inUse: [MicrophoneDevice], systemInput: MicrophoneDevice?) -> [MicrophoneDevice] {
        let unique = Dictionary(inUse.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first }).values
        guard !unique.isEmpty else { return systemInput.map { [$0] } ?? [] }
        return unique.sorted { $0.uid < $1.uid }
    }

    /// The microphones to record now.
    static func current() -> [MicrophoneDevice] {
        choose(inUse: devicesInUse(), systemInput: systemInput())
    }

    /// The input the Mac is set to use, when there is one.
    static func systemInput() -> MicrophoneDevice? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        return AudioObjectProperty.values(of: system, kAudioHardwarePropertyDefaultInputDevice, as: AudioDeviceID.self).first
            .flatMap(MicrophoneDevice.init(id:))
    }

    /// The input devices that processes other than this app are taking sound from.
    static func devicesInUse() -> [MicrophoneDevice] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let ownProcess = ProcessInfo.processInfo.processIdentifier
        var devices: [MicrophoneDevice] = []
        for process in AudioObjectProperty.values(of: system, kAudioHardwarePropertyProcessObjectList, as: AudioObjectID.self) {
            guard AudioObjectProperty.values(of: process, kAudioProcessPropertyIsRunningInput, as: UInt32.self).first ?? 0 != 0,
                  AudioObjectProperty.values(of: process, kAudioProcessPropertyPID, as: pid_t.self).first != ownProcess else { continue }
            let used = AudioObjectProperty.values(of: process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput, as: AudioDeviceID.self)
            devices += used.compactMap(MicrophoneDevice.init(id:))
        }
        return devices
    }
}
