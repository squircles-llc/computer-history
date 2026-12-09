import CoreAudio
import Foundation

/// The processes Core Audio knows: those that have used sound since they started.
nonisolated enum AudioProcess {
    static var all: [AudioObjectID] {
        AudioObjectProperty.values(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, as: AudioObjectID.self)
    }

    /// Whether a process is this app.
    static func isOwn(_ process: AudioObjectID) -> Bool {
        AudioObjectProperty.values(of: process, kAudioProcessPropertyPID, as: pid_t.self).first == ProcessInfo.processInfo.processIdentifier
    }

    /// Whether a process belongs to one of the excluded apps. An app's helpers, which play
    /// and listen for it, have bundle identifiers that begin with the app's.
    static func belongs(_ process: AudioObjectID, toAnyOf excludedBundleIDs: Set<String>) -> Bool {
        guard !excludedBundleIDs.isEmpty,
              let bundleID = AudioObjectProperty.string(of: process, kAudioProcessPropertyBundleID), !bundleID.isEmpty else { return false }
        return excludedBundleIDs.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }

    /// Whether a process is taking sound from an input device now.
    static func isListening(_ process: AudioObjectID) -> Bool {
        AudioObjectProperty.values(of: process, kAudioProcessPropertyIsRunningInput, as: UInt32.self).first ?? 0 != 0
    }

    /// The input devices a process is taking sound from.
    static func inputDevices(of process: AudioObjectID) -> [AudioDeviceID] {
        AudioObjectProperty.values(of: process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput, as: AudioDeviceID.self)
    }
}
