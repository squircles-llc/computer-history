import Foundation
import OSLog

/// Writes down what was said in recorded sounds, in the background, one sound at a time,
/// oldest first, and stores it in the library.
///
/// It runs apart from capture: sound is recorded whether or not this keeps up, and a sound
/// waits until it is read. In each track of a sound the speech finder finds the stretches
/// of speech; stretches that follow each other are joined into pieces the model writes
/// down at once. Each piece has a time limit, and text that repeats itself in a loop is
/// tried once more with decoding that avoids loops, then left out. The models are loaded
/// while there is work, and let go of a while after it is done.
actor SpeechIndexer {
    /// The engines that do the work, loaded from the model's folder.
    struct Engines: Sendable {
        let finder: any SpeechFinder
        let transcriber: any Transcriber
    }

    typealias EngineLoader = @Sendable (URL) async throws -> Engines

    private enum Command: Sendable {
        case setModel(URL?)
        case readWaitingSounds
        case letGoOfModel(generation: Int)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// The longest a piece may take before it is given up. A piece of 30 seconds takes about
    /// a second on the Neural Engine; this allows for a busy Mac.
    static let pieceTimeLimit: Duration = .seconds(60)
    /// How long the models stay loaded after the last work.
    static let idleTime: Duration = .seconds(120)
    /// How many sounds are looked up at a time.
    private static let batchSize = 10
    private static let sourceName = "SpeechIndexer"

    private let library: Library
    private let loadEngines: EngineLoader
    /// Measures the time limit of a piece and how long the models stay loaded.
    private let clock: any Clock<Duration>
    private let commands: AsyncStream<Command>.Continuation
    private var directory: URL?
    private var engines: Engines?
    /// Raised by each piece of work, so that a later one keeps the models loaded.
    private var generation = 0
    private var deviceID: Int64?
    private nonisolated static let logger = Logger(subsystem: "Transcription", category: "SpeechIndexer")

    init(
        library: Library, clock: any Clock<Duration> = ContinuousClock(),
        loadEngines: @escaping EngineLoader = SpeechIndexer.loadStandardEngines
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

    /// Uses the model in `directory` from now on, or none when it is `nil`, and reads the
    /// sounds that wait.
    nonisolated func setModel(_ directory: URL?) {
        commands.yield(.setModel(directory))
        commands.yield(.readWaitingSounds)
    }

    /// Reads the complete sounds that nobody has read yet.
    nonisolated func readWaitingSounds() {
        commands.yield(.readWaitingSounds)
    }

    /// Returns once everything asked for so far is done.
    nonisolated func drain() async {
        await withCheckedContinuation { commands.yield(.drain($0)) }
    }

    nonisolated static func loadStandardEngines(_ directory: URL) async throws -> Engines {
        async let finder = SileroSpeechFinder(modelURL: directory.appending(path: TranscriptionModel.speechFinderName))
        async let transcriber = CohereTranscriber(directory: directory)
        return Engines(finder: try await finder, transcriber: try await transcriber)
    }

    private func perform(_ command: Command) async {
        switch command {
        case .setModel(let directory):
            self.directory = directory
            engines = nil
        case .readWaitingSounds:
            await readWaitingSounds()
        case .letGoOfModel(let generation):
            if generation == self.generation { engines = nil }
        case .drain(let continuation):
            continuation.resume()
        }
    }

    private func readWaitingSounds() async {
        guard let directory else { return }
        generation += 1
        defer { scheduleLettingGo() }
        while let sounds = try? await library.soundsAwaitingText(limit: Self.batchSize), !sounds.isEmpty {
            if engines == nil {
                do {
                    engines = try await loadEngines(directory)
                } catch {
                    Self.logger.error("Could not load the transcription model: \(error.localizedDescription)")
                    return
                }
            }
            guard let engines else { return }
            for sound in sounds { await read(sound, with: engines) }
        }
    }

    private func scheduleLettingGo() {
        let generation = generation
        Task { [commands, clock] in
            try? await clock.sleep(for: Self.idleTime)
            commands.yield(.letGoOfModel(generation: generation))
        }
    }

    private func read(_ sound: SoundRecord, with engines: Engines) async {
        let url = library.location.soundURL(relativePath: sound.relativePath)
        var heard: [HeardSpeech] = []
        var isComplete = true
        do {
            for track in SoundTrack.allCases {
                let samples = try await SoundFileReader.samples(of: track, in: url)
                let (speech, complete) = await speech(in: samples, of: track, startingAt: sound.startDate, with: engines)
                heard += speech
                isComplete = isComplete && complete
            }
            if deviceID == nil {
                let device = DeviceIdentity.current
                deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
            }
            try await library.setSpeech(
                heard.sorted { $0.startDate < $1.startDate }, forSound: sound.id, deviceID: deviceID ?? 0,
                model: TranscriptionModel.identifier, source: Self.sourceName, state: isComplete ? .read : .unreadable
            )
        } catch {
            Self.logger.error("Could not read the speech of a sound: \(error.localizedDescription)")
            try? await library.setTextState(.unreadable, forSound: sound.id)
        }
    }

    /// What was said on one track, and whether every piece of it was read.
    private func speech(
        in samples: [Float], of track: SoundTrack, startingAt startDate: Date, with engines: Engines
    ) async -> ([HeardSpeech], Bool) {
        let rate = Double(SoundTrack.sampleRate)
        let (pieces, isComplete) = await Self.transcribe(samples, with: engines, on: clock)
        let heard = pieces.map { piece, text in
            HeardSpeech(
                track: track, startDate: startDate.addingTimeInterval(Double(piece.lowerBound) / rate),
                endDate: startDate.addingTimeInterval(Double(piece.upperBound) / rate), text: text
            )
        }
        return (heard, isComplete)
    }

    /// The pieces of `samples` in which something was said, with what was said, and whether
    /// every piece was read. `clock` measures the time limit of a piece.
    nonisolated static func transcribe(
        _ samples: [Float], with engines: Engines, on clock: any Clock<Duration> = ContinuousClock()
    ) async -> (pieces: [(range: Range<Int>, text: String)], isComplete: Bool) {
        // A track that stayed silent, as the Mac's sound does while nothing plays, holds no speech.
        guard !SoundGate.isSilent(samples) else { return ([], true) }
        let longest = Int(TranscriptionModel.longestStretch * Double(SoundTrack.sampleRate))
        let stretches: [Range<Int>]
        do {
            stretches = try await engines.finder.speech(in: samples, longest: longest)
        } catch {
            Self.logger.error("Could not find speech: \(error.localizedDescription)")
            return ([], false)
        }
        var pieces: [(range: Range<Int>, text: String)] = []
        var isComplete = true
        for piece in SpeechStretches.merge(stretches, longest: longest) {
            let audio = Array(samples[piece])
            do {
                var text = try await TimeLimit.run(pieceTimeLimit, on: clock) {
                    try await engines.transcriber.transcribe(audio, avoidingRepetition: false)
                }
                if RepetitionCheck.isLooping(text) {
                    text = try await TimeLimit.run(pieceTimeLimit, on: clock) {
                        try await engines.transcriber.transcribe(audio, avoidingRepetition: true)
                    }
                    if RepetitionCheck.isLooping(text) {
                        Self.logger.notice("A piece of speech gave text that repeats itself; it is left out")
                        continue
                    }
                }
                if !text.isEmpty { pieces.append((piece, text)) }
            } catch {
                Self.logger.notice("A piece of speech was not written down: \(String(describing: error))")
                isComplete = false
            }
        }
        return (pieces, isComplete)
    }
}
