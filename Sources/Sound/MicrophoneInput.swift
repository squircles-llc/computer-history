import AVFoundation

/// Records one microphone through a plain `AVAudioEngine` input. There is no voice
/// processing, so the sound of other apps is left as it is.
final class MicrophoneInput {
    let device: MicrophoneDevice
    private let engine = AVAudioEngine()
    private var observer: (any NSObjectProtocol)?

    init(device: MicrophoneDevice) {
        self.device = device
    }

    /// Starts recording.
    /// - Parameter onInterruption: Called when the engine stopped because the device or
    ///   its format changed.
    func start(sink: @escaping SystemSoundTap.Sink, onInterruption: @escaping @MainActor () -> Void) throws {
        let input = engine.inputNode
        let deviceID = device.id
        try input.withAUAudioUnit { try $0.setDeviceID(deviceID) }
        let format = input.outputFormat(forBus: 0)
        try input.installAudioTap(onBus: 0, bufferSize: 4096, format: format, tapProvider: Self.block(sampleRate: format.sampleRate, sink: sink))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            MainActor.assumeIsolated { onInterruption() }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// What gets each buffer, on the engine's thread.
    nonisolated private static func block(
        sampleRate: Double, sink: @escaping SystemSoundTap.Sink
    ) -> @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void {
        { buffer, time in
            let frames = buffer.frameLength
            let channels = Int(buffer.format.channelCount)
            guard frames > 0 else { return }
            var mono = [Float](repeating: 0, count: frames)
            for channel in 0..<channels {
                guard case .float(let samples) = buffer.channelData(channel) else { return }
                for frame in 0..<min(frames, samples.count) { mono[frame] += samples[frame] }
            }
            if channels > 1 { mono = mono.map { $0 / Float(channels) } }
            sink(mono, sampleRate, time.isHostTimeValid ? time.hostTime : mach_absolute_time())
        }
    }
}
