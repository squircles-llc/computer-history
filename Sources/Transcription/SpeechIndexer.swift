import Foundation
import OSLog
import Synchronization

/// Transcribes what was said in recorded sounds, in the background, one window at a time,
/// and stores it in the library.
///
/// It runs apart from capture: sound is recorded whether or not this keeps up. A sound is read
/// while it is still being recorded: each time more of its file is on disk, the windows that
/// it settles are transcribed (`SoundReading`), so that what was said is found about a minute
/// later, however long the recording goes on. The other sounds that wait are those whose
/// recording ended with a window not transcribed, and every sound when new models or new code
/// make the speech again. They are read oldest first when the system has the work that waits
/// done (`WaitingWork`), and that reading stops before its next window when asked to, when
/// a sound was just written, which is read first, or for a raise. All of it runs at background
/// priority but while someone looks for what was said in the last minutes (`raise(since:)`):
/// the sounds recorded since then are read at the priority of whoever asked, before the
/// sounds that wait.
/// A microphone window whose transcript repeats what
/// the Mac played over its time (`EchoInTranscript`) is transcribed again cleaned of what it
/// heard of the Mac's own sound (`EchoCancellation`); elsewhere it is kept exactly as heard.
/// The model transcribes each window within a time limit, and again at a temperature while
/// its text looks like a loop or the model was not sure of it (`DecodingFallback`). The text
/// is kept as the model writes it, one sentence at a time, each placed at its words, under
/// the provenance of the models' files and this code, and each window is noted as
/// transcribed, so that after a restart the reading goes on from there. A window the model
/// fails on, or does not finish in time, is not given up: that happens while other work keeps
/// the Neural Engine busy, and says more about the Mac at the time than about the sound. Its
/// sound waits, the other sounds are read meanwhile, and the window is tried again at the
/// next reading: when more sound is on disk, or with the sounds that wait. The models are
/// loaded when a window is ready, and let go of a while after the last one.
///
/// Each track of sound is a sound of its own (`SoundTrack`). A window of the microphones is
/// transcribed only once what the Mac played over its time is: every track of what was played
/// there is settled (`SettledSound`) and transcribed past it. What the Mac played over a
/// microphone sound, all its tracks added together, is read beside it as the reference the
/// echo canceller takes out. The sounds of what was played that wait are read before those of
/// the microphones.
actor SpeechIndexer {
    /// What transcribes the speech of a sound, loaded from the models' folder.
    struct Engines: Sendable {
        let transcriber: any Transcriber
        let echoCanceller: any EchoCanceller
    }

    typealias EnginesLoader = @Sendable (URL) async throws -> Engines

    /// Where the transcription of a sound stands between readings.
    private struct Reading {
        let path: String
        var reading: SoundReading
        /// Where the sound was transcribed to before the reading began.
        let transcribed: Int
        /// The window that was taken and not transcribed: it is tried again first.
        var failed: SoundReading.Window?
    }

    /// What became of a window, or of the reading of a sound.
    private enum Outcome {
        /// It was stored, or read as far as the file on disk goes.
        case done
        /// The library did not keep it: its models changed meanwhile.
        case notKept
        /// The model failed on it, or did not finish in time, or the canceller failed on its
        /// sound.
        case failed
        /// It was not tried: the work was asked to stop.
        case deferred
        /// It was not tried: the models could not be loaded, which every sound would meet.
        case notLoaded
        /// A window of the microphones waits for what the Mac played over its time to be
        /// settled and transcribed.
        case waiting
    }

    /// How a reading of the sounds that wait ended.
    private enum WaitingOutcome: Sendable {
        /// No window is left to transcribe.
        case finished
        /// It stopped before its next window for a sound just written, and goes on after it.
        case gaveWay
        /// It was asked to stop, a window failed, or the models could not be loaded.
        case stopped
    }

    /// What the recorder said it wrote.
    private struct Notices {
        /// The sounds it wrote more of since they were last read. A sound written twice
        /// meanwhile is read once, so a reading slower than the recorder's notices does not
        /// fall behind them.
        var written: Set<Int64> = []
        /// Since when each sound waits: from its first notice until a reading of it does not
        /// fail. Each track is a sound of its own, and one that is read says nothing of another.
        private(set) var waitingSince: [Int64: Duration] = [:]

        mutating func add(_ id: Int64, at now: Duration) {
            written.insert(id)
            waitingSince[id] = waitingSince[id] ?? now
        }

        /// Notes that the sound was read, or is no longer read here. What was written of it
        /// meanwhile waits from now on.
        mutating func settle(_ id: Int64, at now: Duration) {
            waitingSince[id] = written.contains(id) ? now : nil
        }

        mutating func settleAll(at now: Duration) {
            for id in waitingSince.keys { settle(id, at: now) }
        }

        func isLate(at now: Duration) -> Bool {
            waitingSince.values.contains { now - $0 >= Lateness.patience }
        }
    }

    private enum Command: Sendable {
        case setModel((directory: URL, provenance: Provenance)?)
        case readRecordedSounds
        case letGoOfModel(generation: Int)
    }

    /// The version of the code between the models' files and the stored speech: reading the
    /// tracks (`SoundFileReader`), the windows (`SoundReading`, `TranscriptionWindows`), the delay
    /// step and the stretches the canceller runs over (`EchoDelay`, `EchoCancellation`), running
    /// the canceller (`DTLNEchoCanceller`, `BlockFFT`), where its output is used
    /// (`EchoInTranscript`), the transcriber's settings (`CohereTranscriber`), when a window is
    /// decoded again (`DecodingFallback`), and the sentences and their times (`Transcript`,
    /// here). Raise it with any change there that changes what is stored: the speech is kept
    /// under it (`Provenance`), and a new version transcribes every sound again.
    static let processingVersion = 7

    /// The longest a window, including its retries, may take before it is left for a later
    /// reading. A window of 35 seconds takes about a second on the Neural Engine; this allows
    /// for a busy Mac.
    static let windowTimeLimit: Duration = .seconds(60)
    /// How long the model stays loaded after the last work.
    static let idleTime: Duration = .seconds(120)
    /// How much of a file is read at a time: a minute of sound.
    static let pieceLength = 60 * SoundTrack.sampleRate
    /// How many sounds are looked up at a time.
    private static let batchSize = 10
    private static let sourceName = "SpeechIndexer"

    private let library: Library
    private let settled: SettledSound
    private let loadEngines: EnginesLoader
    /// Measures the time limit of a window and how long the model stays loaded.
    private let clock: any Clock<Duration>
    /// The work, one piece at a time in the order it was asked for (`OrderedTasks`).
    private let work = OrderedTasks(priority: .background)
    private let notices = Mutex(Notices())
    /// The raises that wait for their sounds to be read: the reading of the sounds that wait
    /// gives way to them. A raise whose waiter is cancelled leaves, and its reading stops.
    private let raises = Mutex<Set<UUID>>([])
    /// How many sentences this indexer has stored, for a raise to say whether it found any.
    private let storedSentenceCount = Mutex(0)
    /// The sounds the recorder writes in this run. While one is still being recorded, the
    /// reading of the sounds that wait leaves it to the reading the recorder asks for.
    private var recorded: Set<Int64> = []
    private var installed: (directory: URL, provenance: Provenance)?
    private var engines: Engines?
    /// Why the engines could not be loaded, until when they are not tried again, and how long
    /// the next pause is.
    private var loadFailure: (error: any Error, until: Duration)?
    private var loadRetry = FrameRetry()
    private let elapsed: @Sendable () -> Duration
    /// The readings of sounds not finished, kept between the times more of them is on disk or a
    /// window is tried again, with where each track was transcribed to before.
    private var readings: [Int64: Reading] = [:]
    /// Microphones waiting for another track to be written or transcribed.
    private var waitingForPlayback: Set<Int64> = []
    private var deletion = 0

    /// A suspended decoder owns a copy of its reading. It must not put that copy
    /// back after the recording has gone.
    func discardDeletedSounds() async {
        deletion += 1
        for id in recorded.union(readings.keys) {
            let path = try? await library.soundAwaitingText(id: id)?.relativePath
            if path == nil {
                recorded.remove(id)
                waitingForPlayback.remove(id)
                settle(id)
            }
            if readings[id]?.path != path { readings[id] = nil }
        }
    }
    /// Raised by each piece of work, so that a later one keeps the model loaded.
    private var generation = 0
    private var deviceID: Int64?
    private nonisolated static let logger = Logger(subsystem: "Transcription", category: "SpeechIndexer")

    /// - Parameter settled: Up to when the recorder's tracks are settled.
    init(
        library: Library, clock: some Clock<Duration>, settled: SettledSound = SettledSound(),
        loadEngines: @escaping EnginesLoader = SpeechIndexer.loadStandardEngines
    ) {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        self.library = library
        self.settled = settled
        self.clock = clock
        self.loadEngines = loadEngines
    }

    /// Has a command performed after the work asked for before.
    private nonisolated func send(_ command: Command) {
        work.add { await self.perform(command) }
    }

    /// Uses the models installed in `directory`, whose files and this code make
    /// `provenance`, from now on, or none when it is `nil`. The sounds that then wait are
    /// read with the work that waits.
    nonisolated func setModel(_ installed: (directory: URL, provenance: Provenance)?) {
        send(.setModel(installed))
    }

    /// Transcribes the windows that the file on disk settles of a sound the recorder has just
    /// written more of.
    nonisolated func readRecordedSound(_ id: Int64) {
        let now = elapsed()
        let (isNew, isLate) = notices.withLock { notices in
            let isNew = notices.written.isEmpty
            notices.add(id, at: now)
            return (isNew, notices.isLate(at: now))
        }
        if isNew { send(.readRecordedSounds) }
        // The empty piece waits for the reading, which raises it.
        if isLate { work.add(priority: .utility) {} }
    }

    /// Transcribes the windows of the sounds that wait that their files on disk settle, oldest
    /// sound first, until none is left or `shouldDefer` says to stop.
    /// Returns whether no window is left to try again.
    nonisolated func readWaitingSounds(shouldDefer: @escaping @Sendable () -> Bool) async -> Bool {
        while true {
            switch await work.add({ await self.readSoundsThatWait(shouldDefer: shouldDefer) }).value {
            case .finished: return true
            case .stopped: return false
            // The recorder's notice is among the work asked for already; this goes behind it.
            case .gaveWay: continue
            }
        }
    }

    /// Transcribes the windows that the files on disk settle of the sounds recorded since
    /// `date`, after the piece of work in hand and before the sounds that wait, at the
    /// priority of the task that awaits this: the wait raises the work it waits for
    /// (`OrderedTasks`). Returns how many sentences were stored from the call on, by it or by
    /// the work before it. The part of a sound still being recorded that is not on disk yet is
    /// read when it is; a window that fails, and what is left when the task that waits is
    /// cancelled, are read with the sounds that wait.
    nonisolated func raise(since date: Date) async -> Int {
        let raise = UUID()
        let before = storedSentenceCount.withLock { $0 }
        raises.withLock { _ = $0.insert(raise) }
        let isWanted = { @Sendable in self.raises.withLock { $0.contains(raise) } }
        await withTaskCancellationHandler {
            await work.add { await self.readSounds(since: date, while: isWanted) }.value
        } onCancel: {
            _ = raises.withLock { $0.remove(raise) }
        }
        _ = raises.withLock { $0.remove(raise) }
        return storedSentenceCount.withLock { $0 } - before
    }

    /// Whether a raise waits for its sounds to be read.
    nonisolated var isRaised: Bool { raises.withLock { !$0.isEmpty } }

    /// Returns once everything asked for so far is done.
    nonisolated func drain() async {
        await work.add {}.value
    }

    nonisolated static func loadStandardEngines(_ directory: URL) async throws -> Engines {
        Engines(
            transcriber: try await CohereTranscriber(directory: directory),
            echoCanceller: try TranscriptionModel.echoCanceller(in: directory)
        )
    }

    private func perform(_ command: Command) async {
        switch command {
        case .setModel(let installed):
            self.installed = installed
            engines = nil
            loadFailure = nil
            loadRetry = FrameRetry()
            readings = [:]
            waitingForPlayback = []
        case .readRecordedSounds:
            await readRecordedSounds()
        case .letGoOfModel(let generation):
            if generation == self.generation { engines = nil }
        }
    }

    /// Reads the sounds the recorder wrote more of, as far as their files on disk go.
    private func readRecordedSounds() async {
        let written = notices.withLock { notices in
            defer { notices.written = [] }
            return notices.written
        }
        recorded.formUnion(written)
        guard let installed else {
            // Nothing can be late without a model.
            settleAll()
            return
        }
        defer { if engines != nil { scheduleLettingGo() } }
        // What was played first, so that the microphones' windows over the same time find it transcribed.
        var sounds: [(id: Int64, sound: SoundRecord?)] = []
        for id in written.union(waitingForPlayback).sorted() { sounds.append((id, try? await library.soundAwaitingText(id: id))) }
        sounds.sort { ($0.sound?.track == .microphone ? 1 : 0, $0.id) < ($1.sound?.track == .microphone ? 1 : 0, $1.id) }
        for (id, sound) in sounds {
            guard let sound else {
                // Transcribed to its end, or deleted while it was being recorded.
                recorded.remove(id)
                waitingForPlayback.remove(id)
                readings[id] = nil
                settle(id)
                continue
            }
            let outcome = await read(sound, provenance: installed.provenance, shouldDefer: { false })
            // Once its recording has ended, a sound with a window still to try waits with the others.
            if sound.endDate != nil {
                recorded.remove(id)
                settle(id)
            }
            switch outcome {
            case .done, .waiting: settle(id)
            case .failed, .notLoaded, .deferred: break
            // Speech that the library no longer keeps (its models changed meanwhile) is not stored.
            case .notKept:
                settleAll()
                return
            }
        }
    }

    private func settle(_ id: Int64) {
        let now = elapsed()
        notices.withLock { $0.settle(id, at: now) }
    }

    private func settleAll() {
        let now = elapsed()
        notices.withLock { $0.settleAll(at: now) }
    }

    /// Reads the sounds that wait, oldest first, but for those the recorder is writing.
    private func readSoundsThatWait(shouldDefer: @escaping @Sendable () -> Bool) async -> WaitingOutcome {
        guard let installed else { return .finished }
        defer { if engines != nil { scheduleLettingGo() } }
        let shouldStop = { shouldDefer() || !self.notices.withLock { $0.written.isEmpty } || self.isRaised }
        var after: (isMicrophone: Bool, id: Int64) = (false, 0)
        var waiting: Set<Int64> = []
        var failed = false
        while let sounds = try? await library.soundsAwaitingText(after: after, limit: Self.batchSize), let last = sounds.last {
            for sound in sounds {
                waiting.insert(sound.id)
                if sound.endDate == nil, recorded.contains(sound.id) { continue }
                // An ended sound waits here, in its own time.
                if sound.endDate != nil { settle(sound.id) }
                switch await read(sound, provenance: installed.provenance, shouldDefer: shouldStop) {
                case .done, .waiting:
                    continue
                case .failed:
                    failed = true
                case .notKept:
                    // Speech that the library no longer keeps (its models changed meanwhile)
                    // is not stored; the next model's sounds are read at the next request.
                    return .finished
                case .deferred:
                    return shouldDefer() ? .stopped : .gaveWay
                case .notLoaded:
                    return .stopped
                }
            }
            after = (last.track == .microphone, last.id)
        }
        // A sound deleted while it was being recorded waits no more.
        readings = readings.filter { waiting.contains($0.key) }
        recorded.formIntersection(waiting)
        waitingForPlayback.formIntersection(waiting)
        return failed || readings.values.contains { $0.failed != nil } ? .stopped : .finished
    }

    /// Reads the sounds recorded since `date`, as far as their files on disk go, while
    /// `isWanted` says so.
    private func readSounds(since date: Date, while isWanted: @escaping @Sendable () -> Bool) async {
        await readRecordedSounds()
        guard let installed else { return }
        defer { if engines != nil { scheduleLettingGo() } }
        var after: (isMicrophone: Bool, id: Int64) = (false, 0)
        while isWanted(), let sounds = try? await library.soundsAwaitingText(since: date, after: after, limit: Self.batchSize), let last = sounds.last {
            for sound in sounds {
                switch await read(sound, provenance: installed.provenance, shouldDefer: { !isWanted() }) {
                case .done, .waiting: settle(sound.id)
                case .failed: continue
                // Speech that the library no longer keeps (its models changed meanwhile) is not
                // stored; what is not read now is read with the sounds that wait.
                case .notKept, .deferred, .notLoaded: return
                }
            }
            after = (last.track == .microphone, last.id)
        }
    }

    /// The engines, loaded if they are not. Each call counts as work that keeps them loaded.
    /// Engines that could not be loaded are tried again after a pause, however many ask.
    private func loadedEngines() async throws -> Engines {
        generation += 1
        if let engines { return engines }
        guard let installed else { throw CancellationError() }
        if let loadFailure, elapsed() < loadFailure.until { throw loadFailure.error }
        do {
            let loaded = try await loadEngines(installed.directory)
            engines = loaded
            loadFailure = nil
            loadRetry = FrameRetry()
            return loaded
        } catch {
            Self.logger.error("Could not load the transcription model: \(error.localizedDescription)")
            loadRetry.advance()
            loadFailure = (error, elapsed() + loadRetry.delay)
            throw error
        }
    }

    private func scheduleLettingGo() {
        let generation = generation
        Task { [weak self, clock] in
            try? await clock.sleep(for: Self.idleTime)
            self?.send(.letGoOfModel(generation: generation))
        }
    }

    /// Transcribes the windows of a sound that its file on disk settles, and stores each, until
    /// a window fails or `shouldDefer` says to stop. A window of the microphones waits for what
    /// the Mac played over its time.
    private func read(_ sound: SoundRecord, provenance: Provenance, shouldDefer: () -> Bool) async -> Outcome {
        let deletion = deletion
        waitingForPlayback.remove(sound.id)
        guard let present = try? await library.soundAwaitingText(id: sound.id), present.relativePath == sound.relativePath else { return .done }
        let url = library.location.soundURL(relativePath: sound.relativePath)
        // A reading goes from the sound's start: the canceller's run over a stretch goes on
        // from window to window, and its memory is not stored. The windows transcribed before
        // come out the same, and are passed over.
        var current: Reading
        if let kept = readings.removeValue(forKey: sound.id), kept.path == sound.relativePath {
            current = kept
        } else {
            guard let end = try? await library.transcribedEnd(ofSound: sound.id) else { return .done }
            current = Reading(path: sound.relativePath, reading: SoundReading(isMicrophone: sound.track == .microphone), transcribed: end, failed: nil)
        }
        let rate = Double(SoundTrack.sampleRate)
        // Whether all of the file that is on disk, and of what was played over it, has been read.
        var readToDisk = false
        do {
            while true {
                if current.failed != nil || current.reading.hasWindow {
                    guard !shouldDefer() else {
                        if deletion == self.deletion { readings[sound.id] = current }
                        return .deferred
                    }
                    if current.failed == nil, current.reading.isMicrophone {
                        // The Mac's words over the time the window could hear them are known first.
                        let start = sound.startDate.addingTimeInterval(Double(current.reading.next - EchoDelay.longest) / rate)
                        let end = sound.startDate.addingTimeInterval(Double(current.reading.nextReach) / rate)
                        guard try await library.isPlayedSpeechSettled(from: start, to: end) else {
                            if deletion == self.deletion {
                                readings[sound.id] = current
                                waitingForPlayback.insert(sound.id)
                            }
                            return .waiting
                        }
                    }
                    let engines: Engines
                    do {
                        engines = try await loadedEngines()
                    } catch {
                        if deletion == self.deletion { readings[sound.id] = current }
                        return .notLoaded
                    }
                    let window: SoundReading.Window
                    if let failed = current.failed {
                        window = failed
                    } else {
                        let taken: SoundReading.Window?
                        do {
                            taken = try await current.reading.nextWindow(with: engines.echoCanceller)
                        } catch is CancellationError {
                            // A cleaning stopped part way is not gone on with: the sound is read
                            // again, from where its transcripts end, when its turn comes again.
                            return .deferred
                        } catch {
                            // Nor is one that failed; the other sounds go first, and this one is
                            // tried again, from where its transcripts end, at the next request.
                            Self.logger.error("Could not take the Mac's sound out of the microphone's: \(error.localizedDescription)")
                            return .failed
                        }
                        guard let next = taken else { break }
                        guard next.range.upperBound > current.transcribed else { continue }
                        window = next
                    }
                    switch try await store(window, of: sound, with: engines, provenance: provenance) {
                    case .done:
                        current.failed = nil
                    case .notKept, .deferred, .notLoaded, .waiting:
                        // A sound deleted meanwhile is done with; otherwise the models changed.
                        return try await library.soundAwaitingText(id: sound.id) == nil ? .done : .notKept
                    case .failed:
                        current.failed = window
                        if deletion == self.deletion { readings[sound.id] = current }
                        return .failed
                    }
                } else if current.reading.isFinished {
                    return try await library.setTextState(.read, forSound: sound, provenance: provenance) ? .done : .notKept
                } else if readToDisk {
                    break
                } else {
                    let samples: [Float]
                    do {
                        samples = try await SoundFileReader.samples(
                            ofTrack: sound.trackIndex, in: url, from: current.reading.end, limit: Self.pieceLength
                        )
                    } catch is CancellationError {
                        return .deferred
                    } catch {
                        // Only the sound's own finished file can make it unreadable. A growing
                        // file may have no finished fragment yet.
                        if sound.endDate == nil { break }
                        Self.logger.error("Could not read a sound: \(error.localizedDescription)")
                        _ = try await library.setTextState(.unreadable, forSound: sound, provenance: provenance)
                        return .done
                    }
                    var taken = samples.count
                    if current.reading.isMicrophone, !samples.isEmpty {
                        let start = current.reading.end
                        let history = start == 0 ? EchoDelay.longest : 0
                        let reference = try await played(over: sound, from: start - history, count: history + samples.count)
                        taken = max(0, reference.system.count - history)
                        if taken > 0 {
                            current.reading.append(Array(samples.prefix(taken)), reference: reference.system, playback: reference.playback)
                        }
                        if taken < samples.count, deletion == self.deletion {
                            if reference.needsTime {
                                let until = sound.startDate.addingTimeInterval(Double(start + samples.count) / rate)
                                settled.wake(sound.id, at: until) { [weak self] in self?.readRecordedSound(sound.id) }
                            } else {
                                waitingForPlayback.insert(sound.id)
                            }
                        }
                    } else {
                        current.reading.append(samples)
                    }
                    if taken < samples.count {
                        readToDisk = true
                    } else if samples.count < Self.pieceLength {
                        // Nothing more on disk: the file is complete, or more of it is to come.
                        if sound.endDate != nil {
                            current.reading.complete()
                        } else {
                            readToDisk = true
                        }
                    }
                }
            }
        } catch is CancellationError {
            return .deferred
        } catch {
            Self.logger.error("Could not index a sound: \(error.localizedDescription)")
            return .failed
        }
        if deletion == self.deletion { readings[sound.id] = current }
        return .done
    }

    /// What the Mac played over `count` samples of a sound of the microphones from `start`, on
    /// every track of what was played added together, lined up with the microphones' samples:
    /// silence where nothing was played. It stops where that is not known yet: past the moment
    /// the recorder's tracks are settled, or past the end on disk of a track still being written.
    private func played(over microphone: SoundRecord, from start: Int, count: Int) async throws -> (system: [Float], playback: [Float], needsTime: Bool) {
        let rate = Double(SoundTrack.sampleRate)
        let from = microphone.startDate.addingTimeInterval(Double(start) / rate)
        var known = min(count, max(0, Int((settled.current.timeIntervalSince(from) * rate).rounded())))
        guard known > 0 else { return ([], [], true) }
        let settledCount = known
        var sum = [Float](repeating: 0, count: known)
        var playback = sum
        let to = from.addingTimeInterval(Double(known) / rate)
        for sound in try await library.sounds(from: from, to: to) where sound.track.isPlayed {
            // The sound's start, in the microphones' positions: both are on the recorder's whole seconds.
            let offset = Int((sound.startDate.timeIntervalSince(microphone.startDate) * rate).rounded())
            let first = max(start, offset)
            let last = start + known
            guard first < last else { continue }
            let samples: [Float]
            do {
                samples = try await SoundFileReader.samples(
                    ofTrack: sound.trackIndex, in: library.location.soundURL(relativePath: sound.relativePath), from: first - offset, limit: last - first
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A missing reference does not make the microphone unreadable. A growing
                // file may not have its first fragment yet.
                samples = []
            }
            if sound.track == .played {
                for (index, sample) in samples.enumerated() { playback[first - start + index] += sample }
            } else {
                for (index, sample) in samples.enumerated() { sum[first - start + index] += sample }
            }
            if sound.endDate == nil, samples.count < last - first { known = first - start + samples.count }
        }
        return (Array(sum.prefix(known)), Array(playback.prefix(known)), known == settledCount && known < count)
    }

    /// Transcribes one window and stores what was said in it.
    private func store(_ window: SoundReading.Window, of sound: SoundRecord, with engines: Engines, provenance: Provenance) async throws -> Outcome {
        var heard: [HeardSpeech] = []
        // A window of digital silence holds nothing to transcribe.
        if !SoundGate.isDigitalSilence(window.samples[...]) {
            guard var transcript = await transcribe(window.samples, with: engines) else { return .failed }
            var cleaned: [Range<Int>] = []
            if let clean = window.cleaned {
                guard let repeats = try await repeatsTheMac(transcript, in: window, of: sound, with: engines) else { return .failed }
                if repeats {
                    guard let again = await transcribe(clean.samples, with: engines) else { return .failed }
                    transcript = again
                    cleaned = clean.stretches
                }
            }
            heard = Self.speech(in: transcript, of: window, startingAt: sound.startDate, cleaned: cleaned, by: engines.echoCanceller.identifier)
        }
        if deviceID == nil {
            let device = DeviceIdentity.current
            deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        }
        let kept = try await library.setSpeech(
            heard, in: window.range, of: sound, deviceID: deviceID ?? 0, provenance: provenance, source: Self.sourceName
        )
        if kept { storedSentenceCount.withLock { $0 += heard.count } }
        return kept ? .done : .notKept
    }

    /// The transcript of a window's samples, decoded again while it looks like a loop or the
    /// model was not sure of it (`DecodingFallback`), or `nil` when the model failed on them or
    /// did not finish a decoding in time.
    private func transcribe(_ samples: [Float], with engines: Engines) async -> Transcript? {
        do {
            return try await TimeLimit.run(Self.windowTimeLimit, on: clock) {
                try await DecodingFallback.transcript(in: samples) { piece, temperature in
                    try Task.checkCancellation()
                    return try await engines.transcriber.transcribe(piece, temperature: temperature)
                }
            }
        } catch {
            let reason = error is TimeLimit.Exceeded ? "it took longer than the time limit" : String(describing: error)
            Self.logger.notice("Could not transcribe a window of sound now: \(reason)")
            return nil
        }
    }

    /// Whether the transcript of a microphone window repeats what the Mac's track was
    /// transcribed to, or what this app played, over the window's time or up to
    /// `EchoDelay.longest` before it, when the microphone may have heard it; `nil` when what
    /// this app played could not be transcribed now. Each is compared on its own, so that the
    /// words of one do not hide a repeat of the other. What this app played is recorded sound
    /// played again, whose words are stored at the time it was recorded, so it is transcribed
    /// here for the comparison only, and nothing of it is stored.
    private func repeatsTheMac(_ transcript: Transcript, in window: SoundReading.Window, of sound: SoundRecord, with engines: Engines) async throws -> Bool? {
        let rate = Double(SoundTrack.sampleRate)
        let start = sound.startDate.addingTimeInterval(Double(window.range.lowerBound - EchoDelay.longest) / rate)
        let end = sound.startDate.addingTimeInterval(Double(window.range.upperBound) / rate)
        let system = try await library.playedSpeech(from: start, to: end)
        if EchoInTranscript.isRepeated(system, in: transcript.text) { return true }
        guard let played = window.played else { return false }
        var heard: [String] = []
        // In pieces the model reads: the stretch is a window and the time before it.
        for first in stride(from: 0, to: played.count, by: TranscriptionWindows.length) {
            let piece = Array(played[first..<min(first + TranscriptionWindows.length, played.count)])
            guard !SoundGate.isDigitalSilence(piece[...]) else { continue }
            guard let text = await transcribe(piece, with: engines) else { return nil }
            heard.append(text.text)
        }
        return EchoInTranscript.isRepeated(heard, in: transcript.text)
    }

    /// The sentences of a window's transcript, each placed at its words. A sentence said within
    /// `cleaned`, the stretches of the window that went through the echo canceller before it
    /// was transcribed, names `canceller`.
    nonisolated static func speech(
        in transcript: Transcript, of window: SoundReading.Window, startingAt startDate: Date, cleaned: [Range<Int>], by canceller: String
    ) -> [HeardSpeech] {
        let rate = Double(SoundTrack.sampleRate)
        let windowStart = Double(window.range.lowerBound) / rate
        // A sentence none of whose words was timed is placed over its whole window, the most
        // that is known of when it was said, and says so by its resolution.
        let windowTime = 0...(Double(window.range.count) / rate)
        return transcript.sentences.map { sentence in
            let time = sentence.time ?? windowTime
            let start = windowStart + time.lowerBound
            let end = windowStart + time.upperBound
            let samples = Int(start * rate)..<max(Int(start * rate) + 1, Int((end * rate).rounded(.up)))
            return HeardSpeech(
                startDate: startDate.addingTimeInterval(start), endDate: startDate.addingTimeInterval(end),
                text: sentence.text, resolution: sentence.time == nil ? windowTime.upperBound : 0,
                echoCanceller: cleaned.contains { $0.overlaps(samples) } ? canceller : nil
            )
        }
    }
}
