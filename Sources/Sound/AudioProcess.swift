import CoreAudio
import Foundation

/// The processes Core Audio knows: those that have used sound since they started.
nonisolated enum AudioProcess {
    static var all: [AudioObjectID] {
        AudioObjectProperty.values(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, as: AudioObjectID.self)
    }

    /// Whose a process is: the process, and the app it works for (`ResponsibleApp`). Every
    /// question of which app plays or listens is answered by the app, never by the process's
    /// own bundle identifier, which for a helper is the helper's.
    struct Owner: Equatable, Sendable {
        var processID: pid_t?
        /// The process's own bundle identifier, as Core Audio gives it.
        var bundleID: String?
        var app: ResponsibleApp.App?
    }

    static func owner(of process: AudioObjectID) -> Owner {
        let processID = AudioObjectProperty.values(of: process, kAudioProcessPropertyPID, as: pid_t.self).first
        return Owner(
            processID: processID,
            bundleID: AudioObjectProperty.string(of: process, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 },
            app: processID.map(ResponsibleApp.of)
        )
    }

    /// Whether a process is this app or works for it.
    static func isOwn(_ owner: Owner, ownProcessID: pid_t = ProcessInfo.processInfo.processIdentifier) -> Bool {
        owner.processID == ownProcessID || owner.app?.processID == ownProcessID
    }

    /// Whether a process works for one of the excluded apps.
    static func belongs(_ owner: Owner, toAnyOf excludedBundleIDs: Set<String>) -> Bool {
        owner.app?.bundleID.map(excludedBundleIDs.contains) ?? false
    }

    /// Whether the recording of the Mac's sound leaves a process out: this app's own
    /// processes always, so that what the app plays is never recorded, and the processes
    /// that work for the excluded apps.
    static func isLeftOut(_ owner: Owner, ownProcessID: pid_t, excluding excludedBundleIDs: Set<String>) -> Bool {
        isOwn(owner, ownProcessID: ownProcessID) || belongs(owner, toAnyOf: excludedBundleIDs)
    }

    /// A process other than this app's that takes sound from an input or plays sound now.
    struct Use: Sendable {
        let owner: Owner
        let usesInput: Bool
        let usesOutput: Bool
    }

    /// The processes other than this app's that take sound from an input or play sound now.
    /// The list of processes is walked only while some device is running.
    static func inUse() -> [Use] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let devices = AudioObjectProperty.values(of: system, kAudioHardwarePropertyDevices, as: AudioObjectID.self)
        let isAnyRunning = devices.contains {
            AudioObjectProperty.values(of: $0, kAudioDevicePropertyDeviceIsRunningSomewhere, as: UInt32.self).first ?? 0 != 0
        }
        guard isAnyRunning else { return [] }
        return all.compactMap { process in
            let usesInput = isListening(process)
            let usesOutput = AudioObjectProperty.values(of: process, kAudioProcessPropertyIsRunningOutput, as: UInt32.self).first ?? 0 != 0
            guard usesInput || usesOutput else { return nil }
            let owner = owner(of: process)
            guard !isOwn(owner) else { return nil }
            return Use(owner: owner, usesInput: usesInput, usesOutput: usesOutput)
        }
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
