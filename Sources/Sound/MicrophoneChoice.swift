import CoreAudio
import Foundation

/// Chooses the microphones to record. While other apps have microphones open, those are
/// recorded, all of them: a microphone an app already has open is opened again at no cost,
/// and its sound is what the call or the recording app hears. While no app has one open,
/// the input the Mac is set to use is recorded. With neither there is no microphone.
///
/// While an excluded app has a microphone open, no microphone is recorded, whatever other
/// apps use: a microphone hears the room, and the room holds the excluded app's call, from
/// its speakers and from the person in it.
nonisolated enum MicrophoneChoice {
    /// The microphones to record, or that they are left out for an excluded app.
    enum Choice: Equatable {
        case record([MicrophoneDevice])
        case leftOut
    }

    /// One process taking sound from inputs.
    struct Listener {
        var devices: [MicrophoneDevice]
        var isExcluded: Bool
    }

    static func choose(listeners: [Listener], systemInput: MicrophoneDevice?) -> Choice {
        guard !listeners.contains(where: \.isExcluded) else { return .leftOut }
        let unique = Dictionary(listeners.flatMap(\.devices).map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first }).values
        guard !unique.isEmpty else { return .record(systemInput.map { [$0] } ?? []) }
        return .record(unique.sorted { $0.uid < $1.uid })
    }

    /// The choice now.
    static func current(excluding excludedBundleIDs: Set<String>) -> Choice {
        choose(listeners: listeners(excluding: excludedBundleIDs), systemInput: systemInput())
    }

    /// The input the Mac is set to use, when there is one.
    static func systemInput() -> MicrophoneDevice? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        return AudioObjectProperty.values(of: system, kAudioHardwarePropertyDefaultInputDevice, as: AudioDeviceID.self).first
            .flatMap(MicrophoneDevice.init(id:))
    }

    /// The processes other than this app that are taking sound from inputs.
    static func listeners(excluding excludedBundleIDs: Set<String>) -> [Listener] {
        let apps = ExcludedApps(excludedBundleIDs, counterparts: { _ in [] })
        return AudioProcess.all.filter(AudioProcess.isListening).compactMap { process in
            let owner = AudioProcess.owner(of: process)
            guard !AudioProcess.isOwn(owner) else { return nil }
            return Listener(
                devices: AudioProcess.inputDevices(of: process).compactMap(MicrophoneDevice.init(id:)),
                isExcluded: AudioProcess.belongs(owner, toAnyOf: apps)
            )
        }
    }
}
