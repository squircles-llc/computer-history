import CoreAudio
import Foundation

/// The processes Core Audio knows: those that have used sound since they started.
nonisolated enum AudioProcess {
    static var all: [AudioObjectID] {
        AudioObjectProperty.values(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, as: AudioObjectID.self)
    }

    /// What tells whose a process is.
    struct Owner: Equatable {
        var processID: pid_t?
        var bundleID: String?
    }

    static func owner(of process: AudioObjectID) -> Owner {
        Owner(
            processID: AudioObjectProperty.values(of: process, kAudioProcessPropertyPID, as: pid_t.self).first,
            bundleID: AudioObjectProperty.string(of: process, kAudioProcessPropertyBundleID)
        )
    }

    /// Whether a process is this app.
    static func isOwn(_ process: AudioObjectID) -> Bool {
        owner(of: process).processID == ProcessInfo.processInfo.processIdentifier
    }

    /// Whether a process belongs to one of the excluded apps.
    static func belongs(_ process: AudioObjectID, toAnyOf excludedBundleIDs: Set<String>) -> Bool {
        belongs(owner(of: process), toAnyOf: excludedBundleIDs)
    }

    /// Whether a process belongs to one of the excluded apps. An app's helpers, which play
    /// and listen for it, have bundle identifiers that begin with the app's.
    static func belongs(_ owner: Owner, toAnyOf excludedBundleIDs: Set<String>) -> Bool {
        guard !excludedBundleIDs.isEmpty, let bundleID = owner.bundleID, !bundleID.isEmpty else { return false }
        return excludedBundleIDs.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }

    /// Whether the recording of the Mac's sound leaves a process out: this app's own
    /// process always, so that what the app plays is never recorded, and the processes of
    /// the excluded apps.
    static func isLeftOut(_ owner: Owner, ownProcessID: pid_t, excluding excludedBundleIDs: Set<String>) -> Bool {
        owner.processID == ownProcessID || belongs(owner, toAnyOf: excludedBundleIDs)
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
