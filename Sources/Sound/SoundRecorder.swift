import Accelerate
import AVFoundation
import OSLog

/// Records sound. It lines up the samples of each source by time: what each app plays, what
/// the Mac plays for no app, and the microphones in use. Each track (`SoundTrack`) is decided
/// on one second at a time, apart from the others, whether it holds sound (`SoundGate`), and
/// each stretch of a track with sound is written to a file of its own (`SoundFileWriter`), so
/// that a track is on disk only while it holds sound. Microphones in use at the same time
/// share the microphone track.
///
/// All work is done one command after another in the order the commands came
/// (`OrderedTasks`), so a second is closed only after the samples that came before it.
actor SoundRecorder {
    /// How long after a second it is closed while sources run. Samples of a second that
    /// arrive later are dropped. While a microphone must be checked for excluded apps,
    /// closing a second also waits for a check that covers it, even if a check runs late.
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
        case start(hostTime: UInt64, date: Date, slept: TimeInterval)
        case samples(SoundSource, [Float], sampleRate: Double, hostTime: UInt64, slept: TimeInterval)
        case remove(SoundSource)
        case leaveOut(SoundTrack, hostTime: UInt64)
        case keep(SoundTrack, hostTime: UInt64)
        case checkedMicrophone(through: UInt64?)
        case exclude(ExcludedApps, hostTime: UInt64)
        case settle(hostTime: UInt64)
        case tick(hostTime: UInt64)
        case storeEndings
        case takeSoundsOfEarlierRuns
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
        let start: Int
        /// How many times sound had been lost when the file was begun.
        let losses: Int
    }

    /// A sound whose file is written to its end, and whose row does not say so yet.
    private struct Ending {
        let record: SoundRecord
        /// What the file holds; `nil` when its writer failed and cannot say.
        var content: SoundContent?
        let losses: Int
        var isFromEarlierRun = false
        var attempts = MeasuringAttempts()
        /// Why the last attempt to store the end failed, for the warning.
        var failure: (any Error)?
    }

    /// Where one track stands.
    private struct Track {
        var gate = SoundGate()
        /// The last seconds closed without sound, kept to begin a recording with
        /// (`secondsBeforeSound`), oldest first.
        var secondsBefore: [[Float]] = []
        /// The stretches that are silence whatever was heard, in positions; the last may be
        /// open (`Int.max`).
        var leftOut: [Range<Int>] = []
        var file: OpenFile?

        /// Whether nothing of the track is kept but its floor: no file, no recording, nothing left out.
        var isIdle: Bool { file == nil && !gate.isRecording && leftOut.isEmpty }
    }

    private let library: Library
    private let onSoundWritten: @Sendable (Int64) -> Void
    private let onStorageChange: @Sendable (CapturePipeline.Storage) -> Void
    private let work = OrderedTasks(priority: .userInitiated)
    private var origin: (hostSeconds: Double, date: Date)?
    private var inputs: [SoundSource: Input] = [:]
    private var excluded = ExcludedApps.none
    private var allowedFrom: [String: Int] = [:]
    private var playbackHistory: [(samples: [Float], offset: Int)] = []
    private static let historyLength = secondsBeforeSound + EchoDelay.longest / SoundTrack.sampleRate
    /// The next second to close, counted from the origin.
    private var nextSecond = 0
    /// The last host time covered by the microphone check. Nil when no further check is needed.
    private var microphoneCheckedThrough: UInt64?
    private var tracks: [SoundTrack: Track] = [:]
    /// Up to when every track is settled.
    private let settled: SettledSound
    private var ticker: Task<Void, Never>?
    /// What the ticker waits on between its ticks.
    private let clock: any Clock<Duration>
    /// The host's clock now, in the ticks of the samples' host times.
    private let hostTime: @Sendable () -> UInt64
    /// Core Audio host time stops in sleep. The difference between continuous and host
    /// clocks tells us by how much, independently of a change to the wall clock.
    private let sleepTime: @Sendable () -> TimeInterval
    private var slept: TimeInterval = 0
    /// The ends that are not stored yet. Until they are, a sound counts as still being
    /// recorded, and the microphones' speech waits for it.
    private var endings: [Ending] = []
    private var endingsRetry: Task<Void, Never>?
    private let measure: @Sendable (URL) async throws -> SoundContent
    /// How many times sound could not be written, and whether none is known to be saved since.
    private var losses = 0
    private var lossReason: StorageFailure?
    private var isLosing = false
    private var storage = CapturePipeline.Storage.storing
    private let logger = Logger(subsystem: "Sound", category: "SoundRecorder")

    /// - Parameters:
    ///   - clock: What the recorder waits on between the times it closes seconds.
    ///   - hostTime: The host's clock now, which the samples' host times are on.
    ///   - settled: Where the recorder notes up to when its tracks are settled.
    ///   - onSoundWritten: Called with a sound's identifier each time more of its file is on disk: a fragment of it, or its end.
    ///   - onStorageChange: Receives whether sound is saved, and why not, each time that changes.
    init(
        library: Library, clock: any Clock<Duration>, hostTime: @escaping @Sendable () -> UInt64, settled: SettledSound = SettledSound(),
        sleepTime: @escaping @Sendable () -> TimeInterval = {
            let awake = mach_absolute_time()
            return AVAudioTime.seconds(forHostTime: mach_continuous_time() - awake)
        },
        onStorageChange: @escaping @Sendable (CapturePipeline.Storage) -> Void = { _ in },
        measure: @escaping @Sendable (URL) async throws -> SoundContent = { try await SoundRecorder.measure($0) },
        onSoundWritten: @escaping @Sendable (Int64) -> Void
    ) {
        self.library = library
        self.measure = measure
        self.settled = settled
        self.clock = clock
        self.hostTime = hostTime
        self.sleepTime = sleepTime
        self.onStorageChange = onStorageChange
        self.onSoundWritten = onSoundWritten
        send(.takeSoundsOfEarlierRuns)
    }

    /// Has a command performed after those sent before; await the task to wait for it.
    @discardableResult
    private nonisolated func send(_ command: Command) -> Task<Void, Never> {
        work.add { await self.perform(command) }
    }

    /// Begins listening. Sources may send samples from now on.
    nonisolated func start() {
        send(.start(hostTime: hostTime(), date: Date(), slept: sleepTime()))
    }

    /// Takes mono samples of a source.
    /// - Parameter hostTime: The host time of the first sample.
    nonisolated func submit(_ samples: [Float], from source: SoundSource, sampleRate: Double, hostTime: UInt64) {
        send(.samples(source, samples, sampleRate: sampleRate, hostTime: hostTime, slept: sleepTime()))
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

    /// The microphone samples up to this host time have been checked for excluded apps.
    /// Send nil after leaving the microphone out or when there are no exclusions to check.
    nonisolated func checkedMicrophone(through hostTime: UInt64?) {
        send(.checkedMicrophone(through: hostTime))
    }

    /// Exclusions also cover tracks whose last process has already gone away.
    nonisolated func exclude(_ apps: ExcludedApps, at hostTime: UInt64) {
        send(.exclude(apps, hostTime: hostTime))
    }

    /// Seals the pending seconds and the files that may be cut by a deletion.
    nonisolated func settle() async {
        await send(.settle(hostTime: hostTime())).value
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
        case .start(let hostTime, let date, let sleep):
            // Time counts from the moment of asking, however long the command waited.
            guard origin == nil else { return }
            origin = (AVAudioTime.seconds(forHostTime: hostTime), date)
            slept = sleep
            nextSecond = 0
            noteSettled()
            for track in tracks.keys { tracks[track]?.gate.reset() }
            ticker = Task { [weak self, clock, hostTime = self.hostTime] in
                while !Task.isCancelled {
                    try? await clock.sleep(for: .seconds(1), tolerance: .milliseconds(200))
                    if !Task.isCancelled { self?.send(.tick(hostTime: hostTime())) }
                }
            }
        case .samples(let source, let samples, let sampleRate, let hostTime, let sleep):
            // More than a buffer's worth of sleep opens new files at the new wall time.
            if let prior = origin, sleep - slept > 0.1 {
                await seal(at: hostTime)
                let seconds = AVAudioTime.seconds(forHostTime: hostTime)
                origin = (seconds, prior.date.addingTimeInterval(seconds - prior.hostSeconds + sleep - slept))
                slept = sleep
                noteSettled()
            }
            place(samples, from: source, sampleRate: sampleRate, hostTime: hostTime)
        case .remove(let source):
            guard var input = inputs[source] else { return }
            endStream(of: &input)
            input.isRemoved = true
            inputs[source] = input
        case .leaveOut(let track, let hostTime):
            guard origin != nil, tracks[track]?.leftOut.last?.upperBound != Int.max else { return }
            let position = max(position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime)), nextSecond * SoundTrack.sampleRate)
            tracks[track, default: Track()].leftOut.append(position..<Int.max)
        case .keep(let track, let hostTime):
            guard origin != nil, let last = tracks[track]?.leftOut.last, last.upperBound == Int.max else { return }
            let position = position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime))
            tracks[track]!.leftOut[tracks[track]!.leftOut.count - 1] = last.lowerBound..<max(position, last.lowerBound)
        case .checkedMicrophone(let through):
            microphoneCheckedThrough = through
        case .exclude(let apps, let hostTime):
            let prior = excluded
            excluded = apps
            guard origin != nil else { return }
            let position = max(nextSecond * SoundTrack.sampleRate, position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime)))
            for track in Set(tracks.keys).union(inputs.keys.map(\.track)) {
                guard let app = track.bundleID else { continue }
                if apps.isExcluded(app) {
                    await finishFile(of: track)
                    tracks[track] = nil
                    inputs[.application(app)] = nil
                }
            }
            // A late callback captured before the app came back must stay out.
            for app in prior.identifiers.subtracting(apps.identifiers) {
                allowedFrom[app] = position
            }
        case .settle(let hostTime):
            await seal(at: hostTime)
        case .tick(let hostTime):
            // A queued tick can run much later. It may only close the seconds that
            // were due when it joined the queue, before the next buffers.
            guard let origin else { return }
            var until = AVAudioTime.seconds(forHostTime: hostTime) - Self.latency
            if let microphoneCheckedThrough { until = min(until, AVAudioTime.seconds(forHostTime: microphoneCheckedThrough)) }
            await closeSeconds(before: Int((until - origin.hostSeconds).rounded(.down)))
        case .takeSoundsOfEarlierRuns:
            let left = await library.takeSoundsLeftUnended()
            guard !left.isEmpty else { return }
            endings += left.map { Ending(record: $0.record, content: nil, losses: losses, isFromEarlierRun: true, attempts: $0.attempts) }
            await storeEndings()
        case .storeEndings:
            endingsRetry = nil
            await storeEndings()
        case .stop:
            ticker?.cancel()
            ticker = nil
            await seal(at: hostTime())
            // Nothing is recorded that could be lost, nor that could show that sound is saved again.
            isLosing = false
            tellStorage()
            origin = nil
            microphoneCheckedThrough = nil
            // A new run makes its own microphone choice. A deletion or wake within
            // this run, in contrast, must keep an existing exclusion.
            tracks = [:]
            noteSettled()
        }
    }

    /// A deletion must not leave pending samples that could reappear on disk. Close the
    /// partial second to its last sample and give the next recording a fresh time origin.
    private func seal(at hostTime: UInt64) async {
        guard let origin else { return }
        for source in inputs.keys { endStream(of: &inputs[source]!) }
        let heard = inputs.compactMap { $0.key == .played ? nil : $0.value.timeline.end }.max() ?? 0
        let rate = SoundTrack.sampleRate
        // A wake can seal the previous run before another microphone check. A device can
        // also deliver a buffer while the last check is in progress. Keep only checked audio.
        if let microphoneCheckedThrough, tracks[.microphone]?.leftOut.last?.upperBound != Int.max {
            let safe = max(0, position(ofHostSeconds: AVAudioTime.seconds(forHostTime: microphoneCheckedThrough)))
            if safe < heard { tracks[.microphone, default: Track()].leftOut.append(safe..<heard) }
        }
        await closeSeconds(before: (heard + rate - 1) / rate)
        let muted = tracks[.microphone]?.leftOut.last?.upperBound == Int.max
        for track in tracks.keys { await finishFile(of: track) }
        let seconds = max(AVAudioTime.seconds(forHostTime: hostTime), origin.hostSeconds + Double(heard) / Double(rate))
        self.origin = (seconds, origin.date.addingTimeInterval(seconds - origin.hostSeconds))
        nextSecond = 0
        inputs = [:]
        tracks = [:]
        allowedFrom = [:]
        playbackHistory = []
        if muted { tracks[.microphone, default: Track()].leftOut = [0..<Int.max] }
        noteSettled()
    }

    /// Notes up to when the tracks are settled: a file begins `secondsBeforeSound` before the
    /// second it is begun at, and its reference as far back as the longest echo.
    private func noteSettled() {
        let date = origin.map { $0.date.addingTimeInterval(TimeInterval(nextSecond - Self.historyLength)) }
        settled.set(date)
    }

    /// The position of a host time, in samples from the origin.
    private func position(ofHostSeconds seconds: Double) -> Int {
        Int(((seconds - (origin?.hostSeconds ?? seconds)) * Double(SoundTrack.sampleRate)).rounded())
    }

    private func place(_ samples: [Float], from source: SoundSource, sampleRate: Double, hostTime: UInt64) {
        guard origin != nil else { return }
        let byClock = position(ofHostSeconds: AVAudioTime.seconds(forHostTime: hostTime))
        guard byClock + Int(ceil(Double(samples.count) * Double(SoundTrack.sampleRate) / sampleRate)) > nextSecond * SoundTrack.sampleRate else { return }
        if let app = source.track.bundleID {
            guard !excluded.isExcluded(app) else { return }
            if let app = ExcludedApps.reportedIdentifier(app), let start = allowedFrom[app], byClock < start { return }
        }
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

    /// Closes the seconds before the second `closable`, counted from the origin.
    private func closeSeconds(before closable: Int) async {
        guard origin != nil else { return }
        while nextSecond < closable {
            if closable - nextSecond > Self.longestGap {
                // Skip only time without samples. A queue full of received sound can
                // also hold more than a minute, especially at a stop.
                let first = inputs.values.compactMap(\.timeline.firstHeard).min()
                let resume = min(closable, first.map { $0 / SoundTrack.sampleRate } ?? closable)
                if resume - nextSecond > Self.longestGap {
                    for track in tracks.keys {
                        await finishFile(of: track)
                        tracks[track]?.gate.reset()
                        tracks[track]?.secondsBefore = []
                    }
                    for source in inputs.keys { inputs[source]?.timeline.skip(to: resume * SoundTrack.sampleRate) }
                    playbackHistory = []
                    nextSecond = resume
                    noteSettled()
                    continue
                }
            }
            await closeSecond()
            nextSecond += 1
            noteSettled()
        }
    }

    private func closeSecond() async {
        let end = (nextSecond + 1) * SoundTrack.sampleRate
        let start = nextSecond * SoundTrack.sampleRate
        let length = SoundTrack.sampleRate
        var samples: [SoundTrack: [Float]] = [:]
        // Where in the second each track's samples came from a source.
        var heard: [SoundTrack: [Range<Int>]] = [:]
        for source in inputs.keys {
            guard let taken = inputs[source]?.timeline.take(upTo: end) else { continue }
            let track = source.track
            samples[track] = samples[track].map { vDSP.add($0, taken.samples) } ?? taken.samples
            heard[track, default: []] += taken.heard.map { ($0.lowerBound - start)..<($0.upperBound - start) }
        }
        inputs = inputs.filter { _, input in
            input.timeline.end > end || (!input.isRemoved && (input.next ?? 0) > end - Int(Self.latency) * length)
        }
        // A track that nothing came for still has its second closed: its file ends after
        // enough silence, and what is left out of it moves on.
        for track in tracks.keys where samples[track] == nil {
            samples[track] = [Float](repeating: 0, count: length)
            heard[track] = []
        }
        // Microphones added together may go past the loudest a sample can be.
        if let microphone = samples[.microphone] { samples[.microphone] = vDSP.clip(microphone, to: -1...1) }
        let playback = samples.removeValue(forKey: .played) ?? [Float](repeating: 0, count: length)
        let wasRecording = tracks[.microphone]?.file != nil
        var microphoneCount = 0
        for track in samples.keys.sorted(by: { $0.kind + ($0.bundleID ?? "") < $1.kind + ($1.bundleID ?? "") }) {
            var state = tracks[track, default: Track()]
            var trackSamples = samples[track]!
            var trackHeard = heard[track]!
            for stretch in state.leftOut where stretch.overlaps(start..<end) {
                let cut = (stretch.lowerBound - start)..<(stretch.upperBound - start)
                let within = cut.clamped(to: 0..<length)
                trackSamples.replaceSubrange(within, with: repeatElement(0, count: within.count))
                trackHeard = trackHeard.flatMap { Self.subtract(within, from: $0) }
            }
            state.leftOut = state.leftOut.filter { $0.upperBound > end }
            let decision = state.gate.decide(trackSamples, heard: trackHeard, isPlayed: track.isPlayed)
            let count = trackHeard.map(\.upperBound).max() ?? 0
            if track == .microphone { microphoneCount = count }
            switch decision {
            case .skip:
                state.secondsBefore.append(trackSamples)
                if state.secondsBefore.count > Self.secondsBeforeSound { state.secondsBefore.removeFirst() }
            case .begin, .keep, .end:
                let before = state.secondsBefore
                state.secondsBefore = []
                tracks[track] = state
                if decision == .begin {
                    await beginFile(of: track, at: nextSecond - before.count)
                    for (index, previous) in before.enumerated() {
                        await write(previous, to: track, at: nextSecond - before.count + index)
                    }
                }
                await write(trackSamples, to: track, at: nextSecond, count: count)
                if decision == .end { await finishFile(of: track) }
                state = tracks[track]!
            }
            // A track of a source that is gone is forgotten once nothing of it is kept; the
            // microphones' keeps its floor, which a microphone opened again goes on from.
            let hasSource = inputs.keys.contains { $0.track == track }
            if !hasSource, state.isIdle, track != .microphone {
                tracks[track] = nil
            } else {
                tracks[track] = state
            }
        }
        // The echo reference never opens a recording. Keep the preceding seconds too:
        // a microphone can hear what played just before the gate opened.
        let recording = tracks[.microphone]?.file != nil
        if (recording || wasRecording) && microphoneCount > 0 {
            for (index, previous) in playbackHistory.enumerated() {
                await writeReference(previous.samples, at: nextSecond - playbackHistory.count + index, offset: previous.offset)
            }
            await writeReference(playback, at: nextSecond, count: microphoneCount)
            playbackHistory = []
        }
        if !recording { await finishFile(of: .played) }
        // A microphone may return within the echo delay. Hold the unrecorded part
        // of this second until then, without extending the file on its behalf.
        if microphoneCount < length || !(recording || wasRecording) {
            playbackHistory.append((playback, recording || wasRecording ? microphoneCount : 0))
            if playbackHistory.count > Self.historyLength { playbackHistory.removeFirst() }
        }
    }

    private func writeReference(_ samples: [Float], at second: Int, offset: Int = 0, count: Int = SoundTrack.sampleRate) async {
        if tracks[.played]?.file == nil {
            guard !SoundGate.isDigitalSilence(samples[offset..<count]) else { return }
            await beginFile(of: .played, at: second, offset: offset)
        }
        await write(samples, to: .played, at: second, count: count)
    }

    /// The parts of `range` outside `cut`.
    private static func subtract(_ cut: Range<Int>, from range: Range<Int>) -> [Range<Int>] {
        [
            range.lowerBound..<max(range.lowerBound, min(range.upperBound, cut.lowerBound)),
            min(range.upperBound, max(range.lowerBound, cut.upperBound))..<range.upperBound,
        ].filter { !$0.isEmpty }
    }

    private func beginFile(of track: SoundTrack, at second: Int, offset: Int = 0) async {
        guard let origin else { return }
        let start = second * SoundTrack.sampleRate + offset
        let date = origin.date.addingTimeInterval(Double(start) / Double(SoundTrack.sampleRate))
        do {
            let record = try await library.beginSound(track, at: date)
            do {
                let writer = try await SoundFileWriter(url: library.location.soundURL(relativePath: record.relativePath))
                tracks[track, default: Track()].file = OpenFile(record: record, writer: writer, start: start, losses: losses)
            } catch {
                endings.append(Ending(record: record, content: nil, losses: losses))
                throw error
            }
        } catch {
            tracks[track]?.gate.reset()
            logger.error("Could not begin a sound file: \(error.localizedDescription)")
            lost(error)
            await storeEndings()
        }
    }

    /// Silence fills a gap only when samples follow. A file ends at its own last
    /// sample, even if another source kept playing.
    private func write(_ samples: [Float], to track: SoundTrack, at second: Int, count: Int = SoundTrack.sampleRate) async {
        guard count > 0, let file = tracks[track]?.file else { return }
        let start = second * SoundTrack.sampleRate
        let next = file.start + file.writer.sampleCount
        let skip = max(next - start, 0)
        guard skip < count else { return }
        do {
            let before = file.writer.sampleCount / SoundFileWriter.fragmentLength
            if next < start { try await file.writer.append([Float](repeating: 0, count: start - next)) }
            try await file.writer.append(skip == 0 && count == samples.count ? samples : Array(samples[skip..<count]))
            if file.writer.sampleCount / SoundFileWriter.fragmentLength > before {
                onSoundWritten(file.record.id)
                saved(begunAt: file.losses)
            }
        } catch {
            logger.error("Could not write sound: \(error.localizedDescription)")
            lost(error)
            await finishFile(of: track)
            tracks[track]?.gate.reset()
        }
    }

    private func finishFile(of track: SoundTrack) async {
        guard let file = tracks[track]?.file else { return }
        tracks[track]?.file = nil
        var content: SoundContent?
        do {
            let byteCount = try await file.writer.finish()
            content = .sound(duration: TimeInterval(file.writer.sampleCount) / TimeInterval(SoundTrack.sampleRate), byteCount: byteCount)
        } catch {
            logger.error("Could not finish a sound file: \(error.localizedDescription)")
            lost(error)
        }
        endings.append(Ending(record: file.record, content: content, losses: file.losses))
        await storeEndings()
    }

    /// Stores the ends of the finished sounds. One that cannot be stored is tried again later,
    /// also after the recording stopped; the next launch finds one that never was.
    private func storeEndings() async {
        var waiting: [Ending] = []
        for var ending in endings {
            do {
                let content = if let known = ending.content { known } else {
                    try await Self.content(of: ending.record, in: library, attempts: &ending.attempts, measure: measure)
                }
                ending.content = content
                try await library.end(ending.record, holding: content)
                onSoundWritten(ending.record.id)
                saved(begunAt: ending.losses)
            } catch {
                logger.error("Could not store the end of sound \(ending.record.id): \(String(describing: error))")
                // That a file of an earlier run cannot be read says nothing about what is recorded now.
                if ending.content != nil || !ending.isFromEarlierRun { ending.failure = error }
                waiting.append(ending)
            }
        }
        endings = waiting
        if !waiting.isEmpty, endingsRetry == nil {
            endingsRetry = Task { [weak self, clock, interval = library.retryInterval] in
                try? await clock.sleep(for: interval, tolerance: .seconds(1))
                self?.send(.storeEndings)
            }
        }
        tellStorage()
    }

    /// What the file of a sound holds. A damaged file is kept, and its sound is as long as that
    /// many bytes usually hold: without an end it would count as being recorded for ever. The
    /// failed attempts tell a damaged file from a cause that passes and from a failing disk
    /// (`MeasuringAttempts`); until they do, the error is thrown and the sound is left open.
    static func content(
        of sound: SoundRecord, in library: Library, attempts: inout MeasuringAttempts, measure: @Sendable (URL) async throws -> SoundContent
    ) async throws -> SoundContent {
        let url = library.location.soundURL(relativePath: sound.relativePath)
        do {
            return try await measure(url)
        } catch {
            let lastSaved = await library.lastSaved
            guard attempts.failed(error, at: .now, lastSaved: lastSaved, pause: library.retryInterval) else { throw error }
            Logger(subsystem: "Sound", category: "SoundRecorder").error("Sound \(sound.id) cannot be read and ends by the size of its file: \(String(describing: error))")
            let byteCount = (try? SoundFileReader.byteCount(of: url)) ?? 0
            return .sound(duration: TimeInterval(byteCount * 8) / TimeInterval(SoundFileWriter.bitRate), byteCount: byteCount)
        }
    }

    private func lost(_ error: any Error) {
        losses += 1
        isLosing = true
        lossReason = StorageFailure(error) ?? lossReason
        tellStorage()
    }

    /// Sound of a file is saved. One begun before the last loss does not show that sound is
    /// saved again.
    private func saved(begunAt losses: Int) {
        guard losses == self.losses else { return }
        isLosing = false
        lossReason = nil
        tellStorage()
    }

    private func tellStorage() {
        let failure = endings.compactMap(\.failure).first
        let current: CapturePipeline.Storage = isLosing ? .notStoring(lossReason) : failure.map { .notStoring(StorageFailure($0)) } ?? .storing
        guard current != storage else { return }
        storage = current
        onStorageChange(current)
    }

    /// What reached the disk of a sound whose file is no longer written.
    static func measure(_ url: URL) async throws -> SoundContent {
        let byteCount = try SoundFileReader.byteCount(of: url)
        guard byteCount > 0 else { return .nothing }
        let duration = try await SoundFileReader.duration(of: url)
        return duration > 0 ? .sound(duration: duration, byteCount: byteCount) : .nothing
    }

    /// Ends the sounds of earlier runs that are left to the recorder (`Library.takeSoundsLeftUnended`),
    /// as at launch, when the recorder has not taken them: while recording is off it never does,
    /// and a sound left open would keep the states of all later time. A file that cannot be
    /// measured is ended by its size by the recorder's rule (`content(of:in:attempts:measure:)`),
    /// with the attempts that failed before; until that rule allows it, and when its end cannot be
    /// stored, the sound is left again, open.
    static func endSoundsLeftUnended(
        in library: Library, measure: @Sendable (URL) async throws -> SoundContent = { try await SoundRecorder.measure($0) }
    ) async {
        for var left in await library.takeSoundsLeftUnended() {
            do {
                try await library.end(left.record, holding: content(of: left.record, in: library, attempts: &left.attempts, measure: measure))
            } catch {
                Logger(subsystem: "Sound", category: "SoundRecorder").error("Could not recover sound \(left.record.id): \(String(describing: error))")
                await library.leaveUnended(left.record, attempts: left.attempts)
            }
        }
    }

    /// Ends the sounds whose files were being written when the app last stopped, keeping
    /// what reached disk, and deletes those of which nothing did.
    static func endInterruptedSounds(in library: Library) async {
        let logger = Logger(subsystem: "Sound", category: "SoundRecorder")
        let launch = Date()
        do {
            for sound in try await library.unendedSounds() {
                var attempts = MeasuringAttempts()
                do {
                    try await library.end(sound, holding: content(of: sound, in: library, attempts: &attempts, measure: { try await measure($0) }))
                } catch {
                    logger.error("Could not recover sound \(sound.id): \(String(describing: error))")
                    await library.leaveUnended(sound, attempts: attempts)
                }
            }
        } catch {
            logger.error("Could not read unfinished sounds: \(String(describing: error))")
            // The recorder ends them, and the use of a microphone that tells of them is kept
            // until then.
            await library.leaveUnreadSoundsUnended(begunBefore: launch)
        }
    }
}
