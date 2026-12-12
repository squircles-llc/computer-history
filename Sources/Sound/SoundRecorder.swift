import Accelerate
import AVFoundation
import OSLog

/// Records sound. It lines up the samples of the Mac's sound, of the microphones in use and
/// of what this app plays by time, decides one second at a time whether there is sound
/// (`SoundGate`, on the Mac's sound and the microphones), and writes each stretch with sound to
/// a file of its own, with a track for each kind of source. Microphones in use at the same time
/// share the microphone track.
///
/// All work is done one command after another in the order the commands came
/// (`OrderedTasks`), so a second is closed only after the samples that came before it.
actor SoundRecorder {
    /// How long after a second it is closed while sources run. Samples of a second that
    /// arrive later are dropped. It is longer than the look at which apps use microphones
    /// takes to come round, so that sound heard while an excluded app listened is still
    /// open to be left out when that is found. At a stop the sources have stopped first,
    /// so every second that holds samples is closed at once.
    static let latency: TimeInterval = 3
    /// A longer stretch without closing seconds (the Mac slept) ends the recording in
    /// progress instead of filling the stretch with silence.
    static let longestGap = 60
    /// How far a source's samples may drift from the times its device gives before they are
    /// placed by those times again.
    private static let driftTolerance = SoundTrack.sampleRate / 20
    private static let sourceName = "SoundRecorder"
    /// How many seconds before the first second with sound a recording keeps: the soft start
    /// of a sentence may stay under the gate's margin in the second before. Endpointers pad
    /// their onsets for the same reason (by 30 ms in Silero VAD, 300 ms in py-webrtcvad's
    /// example); at the gate's resolution of a second, one second covers it.
    static let secondsBeforeSound = 1

    private enum Command: Sendable {
        case start(hostTime: UInt64, date: Date)
        case samples(SoundSource, [Float], sampleRate: Double, hostTime: UInt64)
        case remove(SoundSource)
        case leaveOut(SoundTrack, hostTime: UInt64)
        case keep(SoundTrack, hostTime: UInt64)
        case tick
        case stop
    }

    private struct Input {
        var resampler: SoundResampler
        var timeline: SoundTimeline
        /// Where the next resampled sample goes, while the source keeps time.
        var next: Int?
        /// The source stopped; it is forgotten once its samples are written.
        var isRemoved = false
    }

    private struct OpenFile {
        let record: SoundRecord
        let writer: SoundFileWriter
        /// A gap is part of the recording only if more samples follow.
        var padding = 0
    }

    private let library: Library
    private let onSoundWritten: @Sendable (Int64) -> Void
    private let work = OrderedTasks(priority: .userInitiated)
    private var origin: (hostSeconds: Double, date: Date)?
    private var inputs: [SoundSource: Input] = [:]
    /// The next second to close, counted from the origin.
    private var nextSecond = 0
    private var gate = SoundGate()
    /// The last seconds closed without sound, kept to begin a recording with
    /// (`secondsBeforeSound`), oldest first.
    private var secondsBefore: [[SoundTrack: [Float]]] = []
    /// The stretches of each track that are silence whatever was heard, in positions; the
    /// last may be open (`Int.max`).
    private var leftOut: [SoundTrack: [Range<Int>]] = [:]
    private var file: OpenFile?
    private var ticker: Task<Void, Never>?
    /// What the ticker waits on between its ticks.
    private let clock: any Clock<Duration>
    /// The host's clock now, in the ticks of the samples' host times.
    private let hostTime: @Sendable () -> UInt64
    private let logger = Logger(subsystem: "Sound", category: "SoundRecorder")

    /// - Parameters:
    ///   - clock: What the recorder waits on between the times it closes seconds.
    ///   - hostTime: The host's clock now, which the samples' host times are on.
    ///   - onSoundWritten: Called with a sound's identifier each time more of its file is on disk: a fragment of it, or its end.
    init(
        library: Library, clock: any Clock<Duration>, hostTime: @escaping @Sendable () -> UInt64,
        onSoundWritten: @escaping @Sendable (Int64) -> Void
    ) {
        self.library = library
        self.clock = clock
        self.hostTime = hostTime
        self.onSoundWritten = onSoundWritten
    }

    /// Has a command performed after those sent before; await the task to wait for it.
    @discardableResult
    private nonisolated func send(_ command: Command) -> Task<Void, Never> {
        work.add { await self.perform(command) }
    }

    /// Begins listening. Sources may send samples from now on.
    nonisolated func start() {
        send(.start(hostTime: hostTime(), date: Date()))
    }

    /// Takes mono samples of a source.
    /// - Parameter hostTime: The host time of the first sample.
    nonisolated func submit(_ samples: [Float], from source: SoundSource, sampleRate: Double, hostTime: UInt64) {
        send(.samples(source, samples, sampleRate: sampleRate, hostTime: hostTime))
    }

    /// Forgets a source that stopped, such as a microphone no longer in use, once what it
    /// sent is written.
    nonisolated func remove(_ source: SoundSource) {
        send(.remove(source))
    }

    /// Makes a track silence from a host time on, until `keep` is called for it, whatever
    /// its sources send meanwhile. Seconds closed already are not changed.
    nonisolated func leaveOut(_ track: SoundTrack, from hostTime: UInt64) {
        send(.leaveOut(track, hostTime: hostTime))
    }

    /// Records a track that was left out again, from a host time on.
    nonisolated func keep(_ track: SoundTrack, from hostTime: UInt64) {
        send(.keep(track, hostTime: hostTime))
    }

    /// Enqueue the stop before a subsequent start can submit samples to the old file.
    nonisolated func finishRecording() -> Task<Void, Never> {
        send(.stop)
    }

    nonisolated func stop() async {
        await finishRecording().value
    }

    private func perform(_ command: Command) async {
        switch command {
        case .start(let hostTime, let date):
            // Time counts from the moment of asking, however long the command waited.
            guard origin == nil else { return }
            origin = (AVAudioTime.seconds(forHostTime: hostTime), date)
            nextSecond = 0
            gate.reset()
            ticker = Task { [weak self, clock] in
                while !Task.isCancelled {
                    try? await clock.sleep(for: .seconds(1), tolerance: .milliseconds(200))
                    if !Task.isCancelled { self?.send(.tick) }
                }
            }
        case .samples(let source, let samples, let sampleRate, let hostTime):
            place(samples, from: source, sampleRate: sampleRate, hostTime: hostTime)
        case .remove(let source):
            guard var input = inputs[source] else { return }
            endStream(of: &input)
            input.isRemoved = true
            inputs[source] = input
        case .leaveOut(let track, let hostTime):
            guard origin != nil, leftOut[track]?.last?.upperBound != Int.max else { return }
            let position = max(position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime)), nextSecond * SoundTrack.sampleRate)
            leftOut[track, default: []].append(position..<Int.max)
        case .keep(let track, let hostTime):
            guard origin != nil, let last = leftOut[track]?.last, last.upperBound == Int.max else { return }
            let position = position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime))
            leftOut[track]![leftOut[track]!.count - 1] = last.lowerBound..<max(position, last.lowerBound)
        case .tick:
            await closeSeconds()
        case .stop:
            ticker?.cancel()
            ticker = nil
            for source in inputs.keys { endStream(of: &inputs[source]!) }
            let heard = inputs.values.map(\.timeline.end).max() ?? 0
            await closeSeconds(before: (heard + SoundTrack.sampleRate - 1) / SoundTrack.sampleRate)
            await finishFile()
            origin = nil
            inputs = [:]
            leftOut = [:]
            // The next start may hear other devices in another room.
            gate = SoundGate()
            secondsBefore = []
        }
    }

    /// The position of a host time, in samples from the origin.
    private func position(ofHostSeconds seconds: Double) -> Int {
        Int(((seconds - (origin?.hostSeconds ?? seconds)) * Double(SoundTrack.sampleRate)).rounded())
    }

    private func place(_ samples: [Float], from source: SoundSource, sampleRate: Double, hostTime: UInt64) {
        guard origin != nil else { return }
        let byClock = position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime))
        if var input = inputs[source] {
            // A device that changed its rate, or samples that do not follow on, begin a new
            // stream; the one before ends where it was.
            let followsOn = input.next.map { abs($0 - byClock) <= Self.driftTolerance } ?? false
            if input.resampler.inputRate != sampleRate || !followsOn {
                endStream(of: &input)
            }
            if input.resampler.inputRate != sampleRate {
                guard let resampler = SoundResampler(inputRate: sampleRate) else { return }
                input.resampler = resampler
            }
            inputs[source] = input
        } else {
            guard let resampler = SoundResampler(inputRate: sampleRate) else { return }
            inputs[source] = Input(resampler: resampler, timeline: SoundTimeline(start: nextSecond * SoundTrack.sampleRate), next: nil)
        }
        guard var input = inputs[source] else { return }
        input.isRemoved = false
        let resampled = input.resampler.resample(samples)
        let next = input.next ?? byClock
        input.timeline.place(resampled, at: next)
        input.next = next + resampled.count
        inputs[source] = input
    }

    /// Places the samples the source's resampler held back, and starts its next samples by
    /// the clock.
    private func endStream(of input: inout Input) {
        if let next = input.next {
            let tail = input.resampler.finish()
            input.timeline.place(tail, at: next)
        }
        input.next = nil
    }

    /// Closes every second that ended at least `latency` ago.
    private func closeSeconds() async {
        guard let origin else { return }
        let elapsed = AVAudioTime.seconds(forHostTime: hostTime()) - origin.hostSeconds - Self.latency
        await closeSeconds(before: Int(elapsed.rounded(.down)))
    }

    /// Closes the seconds before the second `closable`, counted from the origin.
    private func closeSeconds(before closable: Int) async {
        guard origin != nil else { return }
        if closable - nextSecond > Self.longestGap {
            await finishFile()
            gate.reset()
            secondsBefore = []
            for source in inputs.keys { inputs[source]?.timeline.skip(to: closable * SoundTrack.sampleRate) }
            nextSecond = closable
            return
        }
        while nextSecond < closable {
            await closeSecond()
            nextSecond += 1
        }
    }

    private func closeSecond() async {
        let end = (nextSecond + 1) * SoundTrack.sampleRate
        let start = nextSecond * SoundTrack.sampleRate
        var tracks: [SoundTrack: [Float]] = [:]
        // Where in the second each track's samples came from a source.
        var heard: [SoundTrack: [Range<Int>]] = [:]
        for track in SoundTrack.allCases {
            tracks[track] = [Float](repeating: 0, count: SoundTrack.sampleRate)
            heard[track] = []
        }
        for source in inputs.keys {
            guard let taken = inputs[source]?.timeline.take(upTo: end) else { continue }
            tracks[source.track] = vDSP.add(tracks[source.track]!, taken.samples)
            heard[source.track]! += taken.heard.map { ($0.lowerBound - start)..<($0.upperBound - start) }
        }
        inputs = inputs.filter { !$0.value.isRemoved || $0.value.timeline.end > end }
        // Microphones added together may go past the loudest a sample can be.
        tracks[.microphone] = vDSP.clip(tracks[.microphone]!, to: -1...1)
        for (track, stretches) in leftOut {
            for stretch in stretches where stretch.overlaps(start..<end) {
                let cut = (stretch.lowerBound - start)..<(stretch.upperBound - start)
                let within = cut.clamped(to: 0..<SoundTrack.sampleRate)
                tracks[track]!.replaceSubrange(within, with: repeatElement(0, count: within.count))
                heard[track] = heard[track]!.flatMap { Self.subtract(within, from: $0) }
            }
            leftOut[track] = stretches.filter { $0.upperBound > end }
        }
        // This app's playback is a reference for removing echo. It cannot begin a
        // recording or extend its end beyond what the Mac or a microphone heard.
        heard.removeValue(forKey: .played)
        let count = heard.values.joined().map(\.upperBound).max() ?? 0
        switch gate.decide(tracks.filter { $0.key != .played }, heard: heard) {
        case .skip:
            secondsBefore.append(tracks)
            if secondsBefore.count > Self.secondsBeforeSound { secondsBefore.removeFirst() }
            return
        case .begin:
            await beginFile(at: origin!.date.addingTimeInterval(TimeInterval(nextSecond - secondsBefore.count)))
            for before in secondsBefore { await write(before) }
            secondsBefore = []
            await write(tracks, count: count)
        case .keep:
            await write(tracks, count: count)
        case .end:
            await write(tracks, count: count)
            await finishFile()
        }
    }

    /// The parts of `range` outside `cut`.
    private static func subtract(_ cut: Range<Int>, from range: Range<Int>) -> [Range<Int>] {
        [
            range.lowerBound..<max(range.lowerBound, min(range.upperBound, cut.lowerBound)),
            min(range.upperBound, max(range.lowerBound, cut.upperBound))..<range.upperBound,
        ].filter { !$0.isEmpty }
    }

    private func beginFile(at date: Date) async {
        do {
            let record = try await library.beginSound(at: date)
            do {
                let writer = try await SoundFileWriter(url: library.location.soundURL(relativePath: record.relativePath))
                file = OpenFile(record: record, writer: writer)
            } catch {
                try await library.deleteEmptySound(record)
                throw error
            }
        } catch {
            logger.error("Could not begin a sound file: \(error.localizedDescription)")
        }
    }

    private func write(_ tracks: [SoundTrack: [Float]], count: Int = SoundTrack.sampleRate) async {
        guard let file else { return }
        guard count > 0 else {
            self.file?.padding += SoundTrack.sampleRate
            return
        }
        do {
            let before = file.writer.sampleCount / SoundFileWriter.fragmentLength
            if file.padding > 0 {
                try await file.writer.append([.system: [Float](repeating: 0, count: file.padding)])
            }
            let samples = count == SoundTrack.sampleRate ? tracks : tracks.mapValues { Array($0.prefix(count)) }
            try await file.writer.append(samples)
            self.file?.padding = SoundTrack.sampleRate - count
            if file.writer.sampleCount / SoundFileWriter.fragmentLength > before { onSoundWritten(file.record.id) }
        } catch {
            logger.error("Could not write sound: \(error.localizedDescription)")
            await finishFile()
            gate.reset()
        }
    }

    private func finishFile() async {
        guard let file else { return }
        self.file = nil
        let byteCount = await file.writer.finish()
        let duration = TimeInterval(file.writer.sampleCount) / TimeInterval(SoundTrack.sampleRate)
        do {
            try await library.endSound(id: file.record.id, at: file.record.startDate.addingTimeInterval(duration), byteCount: byteCount)
            onSoundWritten(file.record.id)
        } catch {
            logger.error("Could not store the end of a sound: \(error.localizedDescription)")
        }
    }

    /// Ends the sounds whose files were being written when the app last stopped, keeping
    /// what reached disk, and deletes those of which nothing did.
    static func endInterruptedSounds(in library: Library) async {
        let logger = Logger(subsystem: "Sound", category: "SoundRecorder")
        do {
            for sound in try await library.unendedSounds() {
                let url = library.location.soundURL(relativePath: sound.relativePath)
                do {
                    let size: Int64
                    do {
                        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                        guard let length = attributes[.size] as? Int64 else { throw SoundFileReader.ReadError.failed(nil) }
                        size = length
                    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                        size = 0
                    }
                    let duration = size == 0 ? 0 : (try await SoundFileReader.duration(of: url))
                    if duration > 0 {
                        try await library.endSound(id: sound.id, at: sound.startDate.addingTimeInterval(duration), byteCount: size)
                    } else {
                        try await library.deleteEmptySound(sound)
                    }
                } catch {
                    logger.error("Could not recover sound \(sound.id): \(String(describing: error))")
                }
            }
        } catch {
            logger.error("Could not read unfinished sounds: \(String(describing: error))")
        }
    }
}
