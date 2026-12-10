import AVFAudio
import Synchronization

/// The Mac's sound output, through `AVAudioEngine`: a player node that is given the sound
/// in short buffers, into the engine's mixer, which converts it to the output device's
/// format. The engine plays on the Mac's default output and follows a change of it.
///
/// The sound comes out of this app's own process, which the recording of the Mac's sound
/// leaves out (`SystemSoundTap`), so what is played is not recorded again.
nonisolated final class EngineSoundOutput: SoundOutput {
    /// Where the engine's sound goes.
    enum Destination {
        /// The Mac's default output device.
        case device
        /// Nowhere: the engine makes its sound when `render` asks for it, at the sample
        /// rate given, and no device is opened.
        case rendering(sampleRate: Double)
    }

    private let destination: Destination

    init(destination: Destination) {
        self.destination = destination
    }

    private struct State {
        var engine: AVAudioEngine?
        var player: AVAudioPlayerNode?
        var observer: (any NSObjectProtocol)?
        /// How many samples the player was given since the engine started.
        var givenSampleCount = 0
    }

    private let state = Mutex(State())
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(SoundTrack.sampleRate), channels: 1, interleaved: false
    )

    func start() throws {
        stop()
        try state.withLock { state in
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            if case .rendering(let sampleRate) = destination, let rendered = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) {
                try engine.enableManualRenderingMode(.offline, format: rendered, maximumFrameCount: 4096)
            }
            engine.attach(player)
            try engine.connectNode(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            try player.playAudio()
            state.engine = engine
            state.player = player
            state.givenSampleCount = 0
            // The engine stops when the output device or its format changes; it is made
            // again on the new one, and what waited in the old one is not heard.
            state.observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                try? self?.start()
            }
        }
    }

    func stop() {
        state.withLock { state in
            if let observer = state.observer { NotificationCenter.default.removeObserver(observer) }
            state.observer = nil
            state.player?.stop()
            state.engine?.stop()
            state.player = nil
            state.engine = nil
        }
    }

    func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty, let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        state.withLock { state in
            guard let player = state.player else { return }
            state.givenSampleCount += samples.count
            player.scheduleBuffer(buffer, completionHandler: nil)
        }
    }

    /// What the player was given less what the engine has taken from it, by the player's
    /// own count of the samples it has played.
    var waitingSampleCount: Int {
        state.withLock { state in
            guard let player = state.player else { return .max }
            // Until the engine has rendered, the node has no time to count from.
            let rendered = player.lastRenderTime.flatMap { $0.isSampleTimeValid ? player.playerTime(forNodeTime: $0) : nil }
            let played = rendered.flatMap { $0.isSampleTimeValid ? $0.sampleTime : nil } ?? 0
            // The player's count goes on while it has nothing to play. That time was silence:
            // it counts as given, or what is given next would seem heard before it is.
            state.givenSampleCount = max(state.givenSampleCount, Int(played))
            return state.givenSampleCount - Int(played)
        }
    }

    /// The next `frameCount` frames of what the engine plays, for an output that renders.
    func render(frameCount: Int) throws -> [Float] {
        guard let engine = state.withLock({ $0.engine }), engine.isInManualRenderingMode,
              let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: engine.manualRenderingMaximumFrameCount) else { return [] }
        var samples: [Float] = []
        while samples.count < frameCount {
            let count = min(AVAudioFrameCount(frameCount - samples.count), engine.manualRenderingMaximumFrameCount)
            guard try engine.renderOffline(count, to: buffer) == .success, let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { break }
            samples += UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        }
        return samples
    }
}
