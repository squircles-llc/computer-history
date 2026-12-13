import CoreAudio
import Foundation

/// Hears one Core Audio device through an input procedure of its own, and passes on each
/// buffer as mono samples with their rate and the host time of the first. Only the device's
/// input streams are used: its output streams, if it has any, stay off for this procedure,
/// so nothing is played through the device and the app is not counted among those playing.
///
/// Nothing is set on the device, so starting it does not change the device's configuration.
/// A change made by someone else (its sample rate, its streams, the device going away) is
/// reported through `onChange`, after which the input no longer hears the device as it
/// should and is to be started again.
final class AudioDeviceInput {
    /// What gets each buffer: mono samples, their rate, and the host time of the first.
    typealias Sink = @Sendable (_ samples: [Float], _ sampleRate: Double, _ hostTime: UInt64) -> Void

    struct Failure: Error, CustomStringConvertible {
        let step: String
        let status: OSStatus
        var description: String { "\(step) failed with status \(status)" }
    }

    /// The properties whose change means the input must be started again.
    private static let watchedProperties: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
        (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
        (kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput),
        (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput),
    ]

    private var device = AudioObjectID(kAudioObjectUnknown)
    private var procedure: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    /// Whether `onChange` was called since the last start: a change often touches several
    /// of the watched properties at once.
    private var isChangeReported = false
    private let queue: DispatchQueue
    private var input: AudioInputQueue?

    /// - Parameter label: The name of the queue the samples arrive on.
    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// Starts hearing `device`.
    /// - Parameter onChange: Called on the main queue, once, when the device's format or
    ///   presence changed.
    func start(_ device: AudioObjectID, sink: @escaping Sink, onChange: @escaping @MainActor () -> Void) throws {
        stop()
        let streams = AudioObjectProperty.values(of: device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput, as: AudioStreamID.self)
        let formats = streams.compactMap { AudioObjectProperty.values(of: $0, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self).first }
        guard !streams.isEmpty, formats.count == streams.count,
              formats.allSatisfy({ $0.mFormatID == kAudioFormatLinearPCM && $0.mFormatFlags & kAudioFormatFlagIsFloat != 0 && $0.mBitsPerChannel == 32 }),
              let sampleRate = formats.first?.mSampleRate, sampleRate > 0
        else { throw Failure(step: "Reading the device's input format", status: kAudioHardwareUnsupportedOperationError) }
        self.device = device
        do {
            let channels = formats.reduce(0) { $0 + Int($1.mChannelsPerFrame) }
            guard channels > 0 else { throw Failure(step: "Reading the input channels", status: kAudioHardwareUnsupportedOperationError) }
            let input = AudioInputQueue(device: device, channels: channels, sampleRate: sampleRate, queue: queue) { buffers, hostTime in
                let samples = Self.mono(buffers)
                if !samples.isEmpty { sink(samples, sampleRate, hostTime) }
            }
            self.input = input
            try check("Creating the input procedure", AudioDeviceCreateIOProcIDWithBlock(&procedure, device, nil, input.block))
            try turnOffOutputStreams()
            listen(onChange)
            try check("Starting the device", AudioDeviceStart(device, procedure))
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        let connected = device != kAudioObjectUnknown && AudioObjectProperty.values(
            of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, as: AudioObjectID.self
        ).contains(device)
        if connected, let listener {
            for (selector, scope) in Self.watchedProperties {
                var address = AudioObjectProperty.address(selector, scope: scope)
                AudioObjectRemovePropertyListenerBlock(device, &address, .main, listener)
            }
        }
        listener = nil
        if connected, let procedure {
            AudioDeviceStop(device, procedure)
            AudioDeviceDestroyIOProcID(device, procedure)
        }
        input?.finish()
        input = nil
        procedure = nil
        device = AudioObjectID(kAudioObjectUnknown)
    }

    /// A device with outputs would otherwise run them for this procedure too, writing silence.
    private func turnOffOutputStreams() throws {
        guard let procedure else { return }
        let count = AudioObjectProperty.values(of: device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput, as: AudioStreamID.self).count
        guard count > 0 else { return }
        // `AudioHardwareIOProcStreamUsage` ends in an array of one flag per stream.
        let size = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + MemoryLayout<UInt32>.size * (count - 1)
        let usage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { usage.deallocate() }
        usage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let header = usage.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        header.pointee.mIOProc = unsafeBitCast(procedure, to: UnsafeMutableRawPointer.self)
        header.pointee.mNumberStreams = UInt32(count)
        var address = AudioObjectProperty.address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeOutput)
        try check("Turning off the device's outputs", AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(size), usage))
    }

    private func listen(_ onChange: @escaping @MainActor () -> Void) {
        isChangeReported = false
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, !self.isChangeReported else { return }
                self.isChangeReported = true
                onChange()
            }
        }
        for (selector, scope) in Self.watchedProperties {
            var address = AudioObjectProperty.address(selector, scope: scope)
            AudioObjectAddPropertyListenerBlock(device, &address, .main, listener)
        }
        self.listener = listener
    }

    private func check(_ step: String, _ status: OSStatus) throws {
        guard status == noErr else { throw Failure(step: step, status: status) }
    }

    /// The samples of one buffer of 32-bit floating-point samples, its channels mixed to mono.
    nonisolated static func mono(_ buffer: AudioBuffer) -> [Float] {
        var single = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
        return withUnsafeMutablePointer(to: &single) { mono(UnsafeMutableAudioBufferListPointer($0)) }
    }

    /// The samples of a list of buffers of 32-bit floating-point samples, every channel of
    /// every buffer mixed to mono. A buffer holds its channels interleaved.
    nonisolated static func mono(_ buffers: UnsafeMutableAudioBufferListPointer) -> [Float] {
        let channels = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
        guard channels > 0, let first = buffers.first, first.mNumberChannels > 0 else { return [] }
        let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * Int(first.mNumberChannels))
        var mixed = [Float](repeating: 0, count: frames)
        for buffer in buffers {
            let width = Int(buffer.mNumberChannels)
            guard let data = buffer.mData, width > 0 else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            let count = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * width))
            for frame in 0..<count {
                for channel in 0..<width { mixed[frame] += samples[frame * width + channel] }
            }
        }
        return channels > 1 ? mixed.map { $0 / Float(channels) } : mixed
    }
}
