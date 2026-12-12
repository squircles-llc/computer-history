import AVFAudio
import OSLog
import Synchronization

/// The Mac's sound output, through `AVAudioEngine`: a source node that the engine asks for
/// sound at each render, into the engine's mixer, which converts it to the output device's
/// format. The engine plays on the Mac's default output and follows a change of it.
///
/// What is given waits in this output's own queue, and the source node takes from it in
/// the render itself, so what the engine took, and when, is known to the sample.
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

    private struct Engine {
        var engine: AVAudioEngine
        var observer: any NSObjectProtocol
    }

    private let engine = Mutex<Engine?>(nil)
    private let queue = SampleQueue()
    private let logger = Logger(subsystem: "Playback", category: "EngineSoundOutput")
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(SoundTrack.sampleRate), channels: 1, interleaved: false
    )

    func start() throws {
        stop()
        try open()
    }

    /// Makes the engine, on the output device as it is now. What waits in the queue goes
    /// on into the new engine.
    private func open() throws {
        guard let format else { return }
        try engine.withLock { current in
            if let current { Self.close(current) }
            current = nil
            let engine = AVAudioEngine()
            if case .rendering(let sampleRate) = destination, let rendered = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) {
                try engine.enableManualRenderingMode(.offline, format: rendered, maximumFrameCount: 4096)
            }
            let queue = queue
            let source = AVAudioSourceNode(format: format) { isSilence, timestamp, frameCount, data in
                let buffers = UnsafeMutableAudioBufferListPointer(data)
                guard let channel = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                let output = UnsafeMutableBufferPointer(start: channel, count: Int(frameCount))
                let hostTime = timestamp.pointee.mFlags.contains(.hostTimeValid) ? timestamp.pointee.mHostTime : nil
                let taken = queue.render(into: output, hostTime: hostTime)
                isSilence.pointee = ObjCBool(taken == 0)
                return noErr
            }
            engine.attach(source)
            try engine.connectNode(source, to: engine.mainMixerNode, format: format)
            try engine.start()
            // The engine stops when the output device or its format changes; it is made
            // again on the new one.
            let observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                do { try open() } catch { logger.error("Could not start the engine again: \(error.localizedDescription)") }
            }
            current = Engine(engine: engine, observer: observer)
        }
    }

    private static func close(_ engine: Engine) {
        NotificationCenter.default.removeObserver(engine.observer)
        engine.engine.stop()
    }

    func stop() {
        engine.withLock { current in
            if let current { Self.close(current) }
            current = nil
        }
        queue.reset()
    }

    func flush() {
        queue.fadeOut(over: PlaybackTime.fadeLength)
    }

    func enqueue(_ samples: [Float]) {
        guard engine.withLock({ $0 != nil }) else { return }
        queue.append(samples)
    }

    var waitingSampleCount: Int {
        engine.withLock { $0 == nil } ? .max : queue.waitingCount
    }

    func heardSampleCount(at hostTime: TimeInterval) -> Double {
        queue.heardCount(at: hostTime)
    }

    /// The next `frameCount` frames of what the engine plays, for an output that renders.
    func render(frameCount: Int) throws -> [Float] {
        guard let engine = engine.withLock({ $0?.engine }), engine.isInManualRenderingMode,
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

/// The samples given to the output that the engine has not taken yet, and the count of
/// what it took. The engine's render thread takes from it; the lock is held only to copy.
private nonisolated final class SampleQueue: Sendable {
    private struct State {
        /// What was given; what the engine took is before `taken`, dropped when more is given.
        var samples: [Float] = []
        var taken = 0
        /// How many samples the engine took since the output was started or last flushed,
        /// less the fade that a flush kept of what waited: the count is below zero until the
        /// fade has been taken.
        var takenCount = 0
        /// The last render that took samples: how many had been taken before it, and when it
        /// played on the host's clock, in seconds (`nil` for an engine that renders into
        /// memory, which has no time on the host's clock).
        var renderStart = 0
        var renderHostTime: TimeInterval?
        /// The most samples that were said to be heard.
        var heardCount = 0.0
    }

    private let state = Mutex(State())

    func append(_ samples: [Float]) {
        state.withLock { state in
            if state.taken > 0 {
                state.samples.removeFirst(state.taken)
                state.taken = 0
            }
            state.samples += samples
        }
    }

    /// Lets go of what waits and starts the counts over.
    func reset() {
        state.withLock { $0 = State() }
    }

    /// Lets go of what waits but for its first `length` samples, which fade out to silence
    /// over a linear ramp, and starts the counts over after them.
    func fadeOut(over length: Int) {
        state.withLock { state in
            var fade = Array(state.samples[state.taken...].prefix(length))
            for index in fade.indices { fade[index] *= Float(fade.count - 1 - index) / Float(fade.count) }
            state = State()
            state.samples = fade
            state.takenCount = -fade.count
            state.renderStart = -fade.count
        }
    }

    var waitingCount: Int {
        state.withLock { $0.samples.count - $0.taken }
    }

    /// Fills `output` with what waits, then silence; called by the engine at each render.
    /// Returns how many samples were taken.
    func render(into output: UnsafeMutableBufferPointer<Float>, hostTime: UInt64?) -> Int {
        state.withLock { state in
            let count = min(output.count, state.samples.count - state.taken)
            if count > 0 {
                state.samples.withUnsafeBufferPointer { samples in
                    output.baseAddress!.update(from: samples.baseAddress! + state.taken, count: count)
                }
                state.renderStart = state.takenCount
                state.renderHostTime = hostTime.map { AVAudioTime.seconds(forHostTime: $0) }
                state.taken += count
                state.takenCount += count
            }
            (output.baseAddress! + count).update(repeating: 0, count: output.count - count)
            return count
        }
    }

    /// How many of the samples given are heard at `hostTime`: those of the renders before
    /// the last, and of the last as far as the time has come into it at the sound's rate.
    /// The engine renders about every 10 ms; between two renders the sound goes on.
    func heardCount(at hostTime: TimeInterval) -> Double {
        state.withLock { state in
            var heard = Double(state.takenCount)
            if let renderHostTime = state.renderHostTime {
                let played = Double(state.renderStart) + (hostTime - renderHostTime) * Double(SoundTrack.sampleRate)
                heard = min(max(played, Double(state.renderStart)), heard)
            }
            state.heardCount = max(heard, state.heardCount)
            return state.heardCount
        }
    }
}
