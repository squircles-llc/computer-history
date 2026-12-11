import AVFAudio
import OSLog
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
        /// Where on the player node's count of samples what it was given ends. The count
        /// starts over when the node does.
        var givenSampleCount = 0
        /// How many samples the output was given since it was started or last flushed.
        var enqueuedSampleCount = 0
        /// The most of them that were said to be heard.
        var heardSampleCount = 0.0
    }

    private let state = Mutex(State())
    private let logger = Logger(subsystem: "Playback", category: "EngineSoundOutput")
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(SoundTrack.sampleRate), channels: 1, interleaved: false
    )

    func start() throws {
        try open()
        state.withLock { state in
            state.enqueuedSampleCount = 0
            state.heardSampleCount = 0
        }
    }

    /// Makes the engine, on the output device as it is now. The count of what was given
    /// and heard goes on: what waited in an engine before this one counts as heard.
    private func open() throws {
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
                try? self?.open()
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

    func flush() {
        state.withLock { state in
            guard let player = state.player else { return }
            // Stopping the node lets go of its buffers and starts its count of samples over.
            player.stop()
            state.givenSampleCount = 0
            state.enqueuedSampleCount = 0
            state.heardSampleCount = 0
            do { try player.playAudio() } catch { logger.error("Could not start the player again: \(error.localizedDescription)") }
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
            state.givenSampleCount = max(state.givenSampleCount, Int(Self.playedSampleCount(of: player))) + samples.count
            state.enqueuedSampleCount += samples.count
            player.scheduleBuffer(buffer, completionHandler: nil)
        }
    }

    /// The player's own count of the samples it has played since it was started. The
    /// count goes on while the player has nothing to play.
    /// - Parameter hostTime: A time on the host's clock to carry the count on to. The
    ///   engine counts at each render, about every 10 ms, and says when on the host's
    ///   clock that was; between two renders the sound goes on at its rate. Without a
    ///   time, the count is that of the last render.
    private static func playedSampleCount(of player: AVAudioPlayerNode, at hostTime: TimeInterval? = nil) -> Double {
        // Until the engine has rendered, the node has no time to count from.
        guard let rendered = player.lastRenderTime, rendered.isSampleTimeValid,
              let played = player.playerTime(forNodeTime: rendered), played.isSampleTimeValid else { return 0 }
        // An engine that renders into memory has no time on the host's clock.
        guard let hostTime, rendered.isHostTimeValid else { return Double(played.sampleTime) }
        return Double(played.sampleTime) + (hostTime - AVAudioTime.seconds(forHostTime: rendered.hostTime)) * played.sampleRate
    }

    /// What the player was given less what the engine has taken from it. Time the player
    /// passed with nothing to play was silence: it counts as given, here and when more is
    /// given, or what is given next would seem heard before it is.
    var waitingSampleCount: Int {
        state.withLock { state in
            guard let player = state.player else { return .max }
            let played = Int(Self.playedSampleCount(of: player))
            state.givenSampleCount = max(state.givenSampleCount, played)
            return state.givenSampleCount - played
        }
    }

    func heardSampleCount(at hostTime: TimeInterval) -> Double {
        state.withLock { state in
            guard let player = state.player else { return state.heardSampleCount }
            let waiting = max(Double(state.givenSampleCount) - Self.playedSampleCount(of: player, at: hostTime), 0)
            let enqueued = Double(state.enqueuedSampleCount)
            state.heardSampleCount = min(max(enqueued - waiting, state.heardSampleCount), enqueued)
            return state.heardSampleCount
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
