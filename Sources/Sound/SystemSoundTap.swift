import Foundation
import CoreAudio

/// Records what the Mac plays, through a Core Audio process tap: every app's sound mixed
/// to mono, without this app's and the excluded apps'. The tap is the only thing in a
/// private aggregate device, so no device's microphone is opened with it, and the system
/// keeps showing notifications while it runs.
///
/// The system asks the user once whether the app may record the Mac's sound. Until the
/// user allows it, the tap gives silence.
final class SystemSoundTap: SystemSoundInput {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private let input = AudioDeviceInput(label: "SystemSoundTap")
    /// The process objects the tap leaves out.
    private var excludedProcesses: Set<AudioObjectID> = []

    /// Starts recording the Mac's sound, leaving out the apps in `excludedBundleIDs` and
    /// the processes that play for them.
    /// - Parameter onChange: Called when the aggregate device's format changed, after which
    ///   the tap is to be made again.
    func start(excluding excludedBundleIDs: Set<String>, sink: @escaping AudioDeviceInput.Sink, onChange: @escaping @MainActor () -> Void) throws {
        stop()
        excludedProcesses = Self.processes(excluding: excludedBundleIDs)
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: Array(excludedProcesses))
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.name = "System Sound"
        try check("Creating the tap", AudioHardwareCreateProcessTap(description, &tap))
        do {
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "System Sound",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: false]],
            ]
            try check("Creating the aggregate device", AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device))
            try input.start(device, sink: sink, onChange: onChange)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        input.stop()
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        device = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private func check(_ step: String, _ status: OSStatus) throws {
        guard status == noErr else { throw AudioDeviceInput.Failure(step: step, status: status) }
    }

    /// A process comes into Core Audio's list when it first uses sound, so the processes to
    /// leave out can be more than those the tap was made with.
    func leavesOutAll(of excludedBundleIDs: Set<String>) -> Bool {
        Self.processes(excluding: excludedBundleIDs) == excludedProcesses
    }

    /// The process objects of this app and of the excluded apps.
    static func processes(excluding excludedBundleIDs: Set<String>) -> Set<AudioObjectID> {
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        return Set(AudioProcess.all.filter {
            AudioProcess.isLeftOut(AudioProcess.owner(of: $0), ownProcessID: ownProcessID, excluding: excludedBundleIDs)
        })
    }
}
