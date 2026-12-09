import Accelerate
import AVFoundation
import OSLog

/// Records sound. It lines up the samples of the Mac's sound and of the microphones in use
/// by time, decides one second at a time whether there is sound (`SoundGate`), and writes
/// each stretch with sound to a file of its own, with a track for each source. Microphones
/// in use at the same time share the microphone track.
///
/// All work arrives through one ordered command stream, so a second is closed only after
/// the samples that came before it.
actor SoundRecorder {
    /// How long after a second it is closed while sources run. Samples of a second that
    /// arrive later are dropped. At a stop the sources have stopped first, so every second
    /// that holds samples is closed at once.
    static let latency: TimeInterval = 1
    /// A longer stretch without closing seconds (the Mac slept) ends the recording in
    /// progress instead of filling the stretch with silence.
    static let longestGap = 60
    /// How far a source's samples may drift from the times its device gives before they are
    /// placed by those times again.
    private static let driftTolerance = SoundTrack.sampleRate / 20
    private static let sourceName = "SoundRecorder"

    private enum Command: Sendable {
        case start
        case samples(SoundSource, [Float], sampleRate: Double, hostTime: UInt64)
        case remove(SoundSource)
        case tick
        case stop(CheckedContinuation<Void, Never>)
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
    }

    private let library: Library
    private let onSoundEnded: @Sendable () -> Void
    private let commands: AsyncStream<Command>.Continuation
    private var origin: (hostSeconds: Double, date: Date)?
    private var inputs: [SoundSource: Input] = [:]
    /// The next second to close, counted from the origin.
    private var nextSecond = 0
    private var gate = SoundGate()
    private var file: OpenFile?
    private var ticker: Task<Void, Never>?
    private let logger = Logger(subsystem: "Sound", category: "SoundRecorder")

    /// - Parameter onSoundEnded: Called after a sound file is complete on disk.
    init(library: Library, onSoundEnded: @escaping @Sendable () -> Void) {
        self.library = library
        self.onSoundEnded = onSoundEnded
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .userInitiated) { [weak self] in
            for await command in stream {
                await self?.perform(command)
            }
        }
    }

    /// Begins listening. Sources may send samples from now on.
    nonisolated func start() {
        commands.yield(.start)
    }

    /// Takes mono samples of a source.
    /// - Parameter hostTime: The host time of the first sample.
    nonisolated func submit(_ samples: [Float], from source: SoundSource, sampleRate: Double, hostTime: UInt64) {
        commands.yield(.samples(source, samples, sampleRate: sampleRate, hostTime: hostTime))
    }

    /// Forgets a source that stopped, such as a microphone no longer in use, once what it
    /// sent is written.
    nonisolated func remove(_ source: SoundSource) {
        commands.yield(.remove(source))
    }

    /// Stops listening and finishes the file being written.
    nonisolated func stop() async {
        await withCheckedContinuation { commands.yield(.stop($0)) }
    }

    private func perform(_ command: Command) async {
        switch command {
        case .start:
            guard origin == nil else { return }
            origin = (AVAudioTime.seconds(forHostTime: mach_absolute_time()), Date())
            nextSecond = 0
            gate.reset()
            ticker = Task { [commands] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200))
                    commands.yield(.tick)
                }
            }
        case .samples(let source, let samples, let sampleRate, let hostTime):
            place(samples, from: source, sampleRate: sampleRate, hostTime: hostTime)
        case .remove(let source):
            inputs[source]?.isRemoved = true
        case .tick:
            await closeSeconds()
        case .stop(let continuation):
            ticker?.cancel()
            ticker = nil
            let heard = inputs.values.map(\.timeline.end).max() ?? 0
            await closeSeconds(before: (heard + SoundTrack.sampleRate - 1) / SoundTrack.sampleRate)
            await finishFile()
            origin = nil
            inputs = [:]
            // The next start may hear other devices in another room.
            gate = SoundGate()
            continuation.resume()
        }
    }

    /// The position of a host time, in samples from the origin.
    private func position(ofHostSeconds seconds: Double) -> Int {
        Int(((seconds - (origin?.hostSeconds ?? seconds)) * Double(SoundTrack.sampleRate)).rounded())
    }

    private func place(_ samples: [Float], from source: SoundSource, sampleRate: Double, hostTime: UInt64) {
        guard origin != nil else { return }
        var input = inputs[source]
        if input?.resampler.inputRate != sampleRate {
            guard let resampler = SoundResampler(inputRate: sampleRate) else { return }
            input = Input(resampler: resampler, timeline: SoundTimeline(start: nextSecond * SoundTrack.sampleRate), next: nil)
        }
        guard var input else { return }
        input.isRemoved = false
        let resampled = input.resampler.resample(samples)
        let byClock = position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime))
        if let next = input.next, abs(next - byClock) <= Self.driftTolerance {
            input.timeline.place(resampled, at: next)
        } else {
            input.timeline.place(resampled, at: byClock)
            input.next = byClock
        }
        input.next = (input.next ?? byClock) + resampled.count
        inputs[source] = input
    }

    /// Closes every second that ended at least `latency` ago.
    private func closeSeconds() async {
        guard let origin else { return }
        let elapsed = AVAudioTime.seconds(forHostTime: mach_absolute_time()) - origin.hostSeconds - Self.latency
        await closeSeconds(before: Int(elapsed.rounded(.down)))
    }

    /// Closes the seconds before the second `closable`, counted from the origin.
    private func closeSeconds(before closable: Int) async {
        guard origin != nil else { return }
        if closable - nextSecond > Self.longestGap {
            await finishFile()
            gate.reset()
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
        var tracks: [SoundTrack: [Float]] = [:]
        for track in SoundTrack.allCases { tracks[track] = [Float](repeating: 0, count: SoundTrack.sampleRate) }
        for source in inputs.keys {
            guard let samples = inputs[source]?.timeline.take(upTo: end) else { continue }
            tracks[source.track] = vDSP.add(tracks[source.track]!, samples)
        }
        inputs = inputs.filter { !$0.value.isRemoved || $0.value.timeline.end > end }
        // Microphones added together may go past the loudest a sample can be.
        tracks[.microphone] = vDSP.clip(tracks[.microphone]!, to: -1...1)
        switch gate.decide(tracks) {
        case .skip:
            return
        case .begin:
            await beginFile(at: origin!.date.addingTimeInterval(TimeInterval(nextSecond)))
            await write(tracks)
        case .keep:
            await write(tracks)
        case .end:
            await write(tracks)
            await finishFile()
        }
    }

    private func beginFile(at date: Date) async {
        do {
            let record = try await library.beginSound(at: date)
            let writer = try SoundFileWriter(url: library.location.soundURL(relativePath: record.relativePath))
            file = OpenFile(record: record, writer: writer)
        } catch {
            logger.error("Could not begin a sound file: \(error.localizedDescription)")
        }
    }

    private func write(_ tracks: [SoundTrack: [Float]]) async {
        guard let file else { return }
        do {
            try await file.writer.append(tracks)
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
            onSoundEnded()
        } catch {
            logger.error("Could not store the end of a sound: \(error.localizedDescription)")
        }
    }

    /// Ends the sounds whose files were being written when the app last stopped, keeping
    /// what reached disk, and deletes those of which nothing did.
    static func endInterruptedSounds(in library: Library) async {
        guard let sounds = try? await library.unendedSounds() else { return }
        for sound in sounds {
            let url = library.location.soundURL(relativePath: sound.relativePath)
            let duration = await SoundFileReader.duration(of: url)
            let byteCount = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            if duration > 0 {
                try? await library.endSound(id: sound.id, at: sound.startDate.addingTimeInterval(duration), byteCount: byteCount)
            } else {
                try? await library.deleteSound(id: sound.id)
            }
        }
    }
}
