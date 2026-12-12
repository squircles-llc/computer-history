import Foundation
import CoreAudio

/// Records what the Mac plays, through a Core Audio process tap: every app's sound mixed
/// to mono, without this app's and the excluded apps'. The tap is the only thing in a
/// private aggregate device, so no device's microphone is opened with it, and the system
/// keeps showing notifications while it runs.
///
/// A tap leaves out process objects, not apps: an app's sound is often played by a process
/// of another bundle that works for it (`ResponsibleApp`), and the tap's own list of
/// bundle identifiers matches each process's own. So the processes are chosen by the app
/// they work for, and the tap's description is changed in place whenever that choice
/// changes, without a gap in the recording.
///
/// The system asks the user once whether the app may record the Mac's sound. Until the
/// user allows it, the tap gives silence.
final class SystemSoundTap: SystemSoundInput {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private let input = AudioDeviceInput(label: "SystemSoundTap")
    /// The tap's identity, which the aggregate device names it by and a changed description keeps.
    private var tapUUID = UUID()

    /// Starts recording the Mac's sound, leaving out the processes that work for the apps
    /// in `excludedBundleIDs`.
    /// - Parameter onChange: Called when the aggregate device's format changed, after which
    ///   the tap is to be made again.
    func start(excluding excludedBundleIDs: Set<String>, sink: @escaping AudioDeviceInput.Sink, onChange: @escaping @MainActor () -> Void) throws {
        stop()
        let description = Self.description(excluding: Self.processes(excluding: excludedBundleIDs))
        tapUUID = description.uuid
        try check("Creating the tap", AudioHardwareCreateProcessTap(description, &tap))
        do {
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "System Sound",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUUID.uuidString, kAudioSubTapDriftCompensationKey: false]],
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

    /// Leaves out the processes that work for the apps in `excludedBundleIDs` now, by
    /// changing the running tap's description. A process comes into Core Audio's list when
    /// it first uses sound, so the processes to leave out change while the apps stay the
    /// same. The description is set again even when the same objects are chosen: an object
    /// of an ended process can stand for a new one, and the tap may have let the old one go.
    func exclude(_ excludedBundleIDs: Set<String>) throws {
        guard tap != kAudioObjectUnknown else { throw AudioDeviceInput.Failure(step: "Changing the tap", status: kAudioHardwareBadObjectError) }
        let changed = Self.description(excluding: Self.processes(excluding: excludedBundleIDs))
        changed.uuid = tapUUID
        var description: CATapDescription? = changed
        var address = AudioObjectProperty.address(kAudioTapPropertyDescription)
        let status = withUnsafeMutablePointer(to: &description) {
            AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout<CATapDescription?>.size), $0)
        }
        try check("Changing the tap", status)
    }

    private static func description(excluding processes: Set<AudioObjectID>) -> CATapDescription {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: processes.sorted())
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.name = "System Sound"
        return description
    }

    /// The process objects of this app and of the excluded apps.
    static func processes(excluding excludedBundleIDs: Set<String>) -> Set<AudioObjectID> {
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let apps = ExcludedApps(excludedBundleIDs, counterparts: { _ in [] })
        return Set(AudioProcess.all.filter {
            AudioProcess.isLeftOut(AudioProcess.owner(of: $0), ownProcessID: ownProcessID, excluding: apps)
        })
    }
}
