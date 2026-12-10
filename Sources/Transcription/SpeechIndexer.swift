import Foundation
import OSLog

/// Transcribes what was said in recorded sounds, in the background, one window at a time,
/// oldest sound first, and stores it in the library.
///
/// It runs apart from capture: sound is recorded whether or not this keeps up. A sound is read
/// while it is still being recorded: each time more of its file is on disk, the windows that
/// it settles are transcribed (`SoundReading`), so that what was said is found about a minute
/// later, however long the recording goes on. The microphone's windows are first cleaned of
/// what it heard of the Mac's own sound (`EchoCancellation`). The model writes each window
/// down within a time limit. The text is kept as the model writes it, one sentence at a time,
/// each placed at its words, under the provenance of the models' files and this code, and each
/// window is noted as transcribed, so that after a restart the reading goes on from there. The
/// models are loaded when a window is ready, and let go of a while after the last one.
actor SpeechIndexer {
    /// What transcribes the speech of a sound, loaded from the models' folder.
    struct Engines: Sendable {
        let transcriber: any Transcriber
        let echoCanceller: any EchoCanceller
    }

    typealias EnginesLoader = @Sendable (URL) async throws -> Engines

    private enum Command: Sendable {
        case setModel((directory: URL, provenance: Provenance)?)
        case readWaitingSounds
        case letGoOfModel(generation: Int)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// The version of the code between the models' files and the stored speech: reading the
    /// tracks (`SoundFileReader`), the windows (`SoundReading`, `TranscriptionWindows`), the delay
    /// step and the stretches the canceller runs over (`EchoDelay`, `EchoCancellation`), running
    /// the canceller (`DTLNEchoCanceller`, `BlockFFT`), the transcriber's settings
    /// (`CohereTranscriber`), and the sentences and their times (`Transcript`, here). Raise it
    /// with any change there that changes what is stored: the speech is kept under it
    /// (`Provenance`), and a new version transcribes every sound again.
    static let processingVersion = 1

    /// The longest a window may take before it is given up. A window of 35 seconds takes
    /// about a second on the Neural Engine; this allows for a busy Mac.
    static let windowTimeLimit: Duration = .seconds(60)
    /// How long the model stays loaded after the last work.
    static let idleTime: Duration = .seconds(120)
    /// How much of a file is read at a time: a minute of sound.
    static let pieceLength = 60 * SoundTrack.sampleRate
    /// How many sounds are looked up at a time.
    private static let batchSize = 10
    private static let sourceName = "SpeechIndexer"

    private let library: Library
    private let loadEngines: EnginesLoader
    /// Measures the time limit of a window and how long the model stays loaded.
    private let clock: any Clock<Duration>
    private let commands: AsyncStream<Command>.Continuation
    private var installed: (directory: URL, provenance: Provenance)?
    private var engines: Engines?
    /// The readings of sounds still being recorded, kept between the times more of them is on
    /// disk, with where each track was transcribed to before.
    private var readings: [Int64: (reading: SoundReading, transcribed: [SoundTrack: Int])] = [:]
    /// Raised by each piece of work, so that a later one keeps the model loaded.
    private var generation = 0
    private var deviceID: Int64?
    private nonisolated static let logger = Logger(subsystem: "Transcription", category: "SpeechIndexer")

    init(
        library: Library, clock: any Clock<Duration> = ContinuousClock(),
        loadEngines: @escaping EnginesLoader = SpeechIndexer.loadStandardEngines
    ) {
        self.library = library
        self.clock = clock
        self.loadEngines = loadEngines
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                await self?.perform(command)
            }
        }
    }

    /// Uses the models installed in `directory`, whose files and this code make
    /// `provenance`, from now on, or none when it is `nil`, and reads the sounds that wait.
    nonisolated func setModel(_ installed: (directory: URL, provenance: Provenance)?) {
        commands.yield(.setModel(installed))
        commands.yield(.readWaitingSounds)
    }

    /// Transcribes the windows of the sounds that wait that their files on disk settle.
    nonisolated func readWaitingSounds() {
        commands.yield(.readWaitingSounds)
    }

    /// Returns once everything asked for so far is done.
    nonisolated func drain() async {
        await withCheckedContinuation { commands.yield(.drain($0)) }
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
            readings = [:]
        case .readWaitingSounds:
            await readWaitingSounds()
        case .letGoOfModel(let generation):
            if generation == self.generation { engines = nil }
        case .drain(let continuation):
            continuation.resume()
        }
    }

    private func readWaitingSounds() async {
        guard let installed else { return }
        defer { if engines != nil { scheduleLettingGo() } }
        var after: Int64 = 0
        var waiting: Set<Int64> = []
        while let sounds = try? await library.soundsAwaitingText(after: after, limit: Self.batchSize), let last = sounds.last {
            for sound in sounds {
                waiting.insert(sound.id)
                // Speech that the library no longer keeps (its models changed meanwhile) is
                // not stored; the next model reads the sounds that wait.
                guard await read(sound, provenance: installed.provenance) else { return }
            }
            after = last.id
        }
        // A sound deleted while it was being recorded waits no more.
        readings = readings.filter { waiting.contains($0.key) }
    }

    /// The engines, loaded if they are not. Each call counts as work that keeps them loaded.
    private func loadedEngines() async throws -> Engines {
        generation += 1
        if let engines { return engines }
        guard let installed else { throw CancellationError() }
        let loaded = try await loadEngines(installed.directory)
        engines = loaded
        return loaded
    }

    private func scheduleLettingGo() {
        let generation = generation
        Task { [commands, clock] in
            try? await clock.sleep(for: Self.idleTime)
            commands.yield(.letGoOfModel(generation: generation))
        }
    }

    /// Transcribes the windows of a sound that its file on disk settles, and stores each.
    /// Returns whether the library kept what was stored.
    private func read(_ sound: SoundRecord, provenance: Provenance) async -> Bool {
        let url = library.location.soundURL(relativePath: sound.relativePath)
        // A reading goes from the sound's start: the canceller's run over a stretch goes on
        // from window to window, and its memory is not stored. The windows transcribed before
        // come out the same, and are passed over.
        var reading: SoundReading
        let transcribed: [SoundTrack: Int]
        if let kept = readings.removeValue(forKey: sound.id) {
            (reading, transcribed) = kept
        } else {
            guard let ends = try? await library.transcribedEnds(ofSound: sound.id) else { return true }
            (reading, transcribed) = (SoundReading(), ends)
        }
        // Whether all of the file that is on disk has been read.
        var readToDisk = false
        do {
            while true {
                if let track = reading.trackWithWindow {
                    let engines: Engines
                    do {
                        engines = try await loadedEngines()
                    } catch {
                        Self.logger.error("Could not load the transcription model: \(error.localizedDescription)")
                        readings[sound.id] = (reading, transcribed)
                        return false
                    }
                    guard let window = try await reading.nextWindow(of: track, with: engines.echoCanceller) else { break }
                    guard window.range.upperBound > transcribed[track] ?? 0 else { continue }
                    guard try await store(window, of: sound, with: engines, provenance: provenance) else { return false }
                } else if reading.isFinished {
                    return try await library.finishSpeech(forSound: sound.id, provenance: provenance)
                } else if readToDisk {
                    break
                } else {
                    let system = try await SoundFileReader.samples(of: .system, in: url, from: reading.end(of: .system), limit: Self.pieceLength)
                    let microphone = try await SoundFileReader.samples(
                        of: .microphone, in: url, from: reading.end(of: .microphone), limit: Self.pieceLength
                    )
                    reading.append(system, to: .system)
                    reading.append(microphone, to: .microphone)
                    if system.count < Self.pieceLength && microphone.count < Self.pieceLength {
                        // Nothing more on disk: the file is complete, or more of it is to come.
                        if sound.endDate != nil {
                            reading.complete()
                        } else {
                            readToDisk = true
                        }
                    }
                }
            }
        } catch {
            // A file still being written may not be readable yet: its first fragment is not
            // on disk. A complete one that cannot be read never will be.
            if sound.endDate != nil {
                Self.logger.error("Could not read the speech of a sound: \(error.localizedDescription)")
                try? await library.setTextState(.unreadable, forSound: sound.id)
                return true
            }
        }
        readings[sound.id] = (reading, transcribed)
        return true
    }

    /// Transcribes one window and stores what was said in it. Returns whether the library kept it.
    private func store(_ window: SoundReading.Window, of sound: SoundRecord, with engines: Engines, provenance: Provenance) async throws -> Bool {
        var heard: [HeardSpeech] = []
        var state = TextState.read
        // A window of digital silence holds nothing to transcribe.
        if !TranscriptionWindows.isDigitalSilence(window.samples[...]) {
            do {
                let transcript = try await TimeLimit.run(Self.windowTimeLimit, on: clock) {
                    try await engines.transcriber.transcribe(window.samples)
                }
                heard = Self.speech(in: transcript, of: window, startingAt: sound.startDate, cleanedBy: engines.echoCanceller.identifier)
            } catch {
                Self.logger.notice("A window of sound was not transcribed: \(String(describing: error))")
                state = .unreadable
            }
        }
        if deviceID == nil {
            let device = DeviceIdentity.current
            deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        }
        return try await library.setSpeech(
            heard, in: TranscribedWindow(track: window.track, range: window.range, state: state), of: sound, deviceID: deviceID ?? 0,
            provenance: provenance, source: Self.sourceName
        )
    }

    /// The sentences of a window's transcript, each placed at its words. A sentence said within
    /// a stretch of the window that went through the echo canceller names `canceller`.
    nonisolated static func speech(
        in transcript: Transcript, of window: SoundReading.Window, startingAt startDate: Date, cleanedBy canceller: String
    ) -> [HeardSpeech] {
        let rate = Double(SoundTrack.sampleRate)
        let windowStart = Double(window.range.lowerBound) / rate
        // A sentence none of whose words was timed is placed over its whole window, the most
        // that is known of when it was said.
        let windowTime = 0...(Double(window.range.count) / rate)
        return transcript.sentences.map { sentence in
            let time = sentence.time ?? windowTime
            let start = windowStart + time.lowerBound
            let end = windowStart + time.upperBound
            let samples = Int(start * rate)..<max(Int(start * rate) + 1, Int((end * rate).rounded(.up)))
            return HeardSpeech(
                track: window.track, startDate: startDate.addingTimeInterval(start), endDate: startDate.addingTimeInterval(end),
                text: sentence.text, echoCanceller: window.cleaned.contains { $0.overlaps(samples) } ? canceller : nil
            )
        }
    }
}
