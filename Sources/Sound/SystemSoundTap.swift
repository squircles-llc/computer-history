import AVFoundation
import CoreAudio

/// Records what the Mac plays, through a Core Audio process tap: every app's sound mixed
/// to mono, without this app's and the excluded apps'. The tap is the only thing in a
/// private aggregate device, so no device's microphone is opened with it, and the system
/// keeps showing notifications while it runs.
///
/// The system asks the user once whether the app may record the Mac's sound. Until the
/// user allows it, the tap gives silence.
final class SystemSoundTap {
    /// What gets each buffer: mono samples, their rate, and the host time of the first.
    typealias Sink = @Sendable (_ samples: [Float], _ sampleRate: Double, _ hostTime: UInt64) -> Void

    struct Failure: Error, CustomStringConvertible {
        let step: String
        let status: OSStatus
        var description: String { "\(step) failed with status \(status)" }
    }

    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var procedure: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "SystemSoundTap", qos: .userInitiated)
    /// The process objects the tap leaves out.
    private(set) var excludedProcesses: Set<AudioObjectID> = []

    /// Starts recording the Mac's sound, leaving out the apps in `excludedBundleIDs` and
    /// the processes that play for them.
    func start(excluding excludedBundleIDs: Set<String>, sink: @escaping Sink) throws {
        stop()
        excludedProcesses = Self.processes(excluding: excludedBundleIDs)
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: Array(excludedProcesses))
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.name = "System Sound"
        try check("Creating the tap", AudioHardwareCreateProcessTap(description, &tap))
        do {
            guard let format = AudioObjectProperty.values(of: tap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription.self).first,
                  format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32 else { throw Failure(step: "Reading the tap's format", status: kAudioHardwareUnsupportedOperationError) }
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "System Sound",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: false]],
            ]
            try check("Creating the aggregate device", AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device))
            let sampleRate = format.mSampleRate
            let channels = Int(max(format.mChannelsPerFrame, 1))
            let isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            let block = Self.block(channels: channels, isInterleaved: isInterleaved, sampleRate: sampleRate, sink: sink)
            try check("Creating the input procedure", AudioDeviceCreateIOProcIDWithBlock(&procedure, device, queue, block))
            try check("Starting the aggregate device", AudioDeviceStart(device, procedure))
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let procedure {
            AudioDeviceStop(device, procedure)
            AudioDeviceDestroyIOProcID(device, procedure)
        }
        procedure = nil
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        device = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private func check(_ step: String, _ status: OSStatus) throws {
        guard status == noErr else { throw Failure(step: step, status: status) }
    }

    /// The process objects of this app and of the excluded apps. An app's helpers, which
    /// play for it, have bundle identifiers that begin with the app's.
    static func processes(excluding excludedBundleIDs: Set<String>) -> Set<AudioObjectID> {
        let ownProcess = ProcessInfo.processInfo.processIdentifier
        return Set(AudioObjectProperty.values(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, as: AudioObjectID.self)
            .filter { process in
                if AudioObjectProperty.values(of: process, kAudioProcessPropertyPID, as: pid_t.self).first == ownProcess { return true }
                guard let bundleID = AudioObjectProperty.string(of: process, kAudioProcessPropertyBundleID), !bundleID.isEmpty else { return false }
                return excludedBundleIDs.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
            })
    }

    /// The procedure that gets each buffer, on the tap's queue.
    nonisolated private static func block(channels: Int, isInterleaved: Bool, sampleRate: Double, sink: @escaping Sink) -> AudioDeviceIOBlock {
        { _, input, inputTime, _, _ in
            let samples = mono(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), channels: channels, isInterleaved: isInterleaved)
            guard !samples.isEmpty else { return }
            sink(samples, sampleRate, inputTime.pointee.mHostTime)
        }
    }

    /// The samples of a buffer list of 32-bit floating-point samples, mixed to mono.
    nonisolated private static func mono(_ buffers: UnsafeMutableAudioBufferListPointer, channels: Int, isInterleaved: Bool) -> [Float] {
        guard let first = buffers.first, let data = first.mData else { return [] }
        if isInterleaved {
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            let samples = data.assumingMemoryBound(to: Float.self)
            guard channels > 1 else { return Array(UnsafeBufferPointer(start: samples, count: frames)) }
            return (0..<frames).map { frame in
                (0..<channels).reduce(Float(0)) { $0 + samples[frame * channels + $1] } / Float(channels)
            }
        }
        let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        var mixed = [Float](repeating: 0, count: frames)
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size) { mixed[frame] += samples[frame] }
        }
        let count = Float(buffers.count)
        return count > 1 ? mixed.map { $0 / count } : mixed
    }
}
