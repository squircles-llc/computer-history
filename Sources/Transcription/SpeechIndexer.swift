import Foundation
import OSLog

/// Writes down what was said in recorded sounds, in the background, one sound at a time,
/// oldest first, and stores it in the library.
///
/// It runs apart from capture: sound is recorded whether or not this keeps up, and a sound
/// waits until it is read. Each track of a sound is cut into the windows the model reads
/// (`TranscriptionWindows`), and the model writes each one down. Each window has a time
/// limit, and text that repeats itself in a loop is tried once more with decoding that
/// avoids loops, then left out. The model is loaded while there is work, and let go of a
/// while after it is done.
actor SpeechIndexer {
    typealias TranscriberLoader = @Sendable (URL) async throws -> any Transcriber

    private enum Command: Sendable {
        case setModel(URL?)
        case readWaitingSounds
        case letGoOfModel(generation: Int)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// The longest a window may take before it is given up. A window of 35 seconds takes
    /// about a second on the Neural Engine; this allows for a busy Mac.
    static let windowTimeLimit: Duration = .seconds(60)
    /// How long the model stays loaded after the last work.
    static let idleTime: Duration = .seconds(120)
    /// How many sounds are looked up at a time.
    private static let batchSize = 10
    private static let sourceName = "SpeechIndexer"

    private let library: Library
    private let loadTranscriber: TranscriberLoader
    /// Measures the time limit of a window and how long the model stays loaded.
    private let clock: any Clock<Duration>
    private let commands: AsyncStream<Command>.Continuation
    private var directory: URL?
    private var transcriber: (any Transcriber)?
    /// Raised by each piece of work, so that a later one keeps the model loaded.
    private var generation = 0
    private var deviceID: Int64?
    private nonisolated static let logger = Logger(subsystem: "Transcription", category: "SpeechIndexer")

    init(
        library: Library, clock: any Clock<Duration> = ContinuousClock(),
        loadTranscriber: @escaping TranscriberLoader = SpeechIndexer.loadStandardTranscriber
    ) {
        self.library = library
        self.clock = clock
        self.loadTranscriber = loadTranscriber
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

    nonisolated static func loadStandardTranscriber(_ directory: URL) async throws -> any Transcriber {
        try await CohereTranscriber(directory: directory)
    }

    private func perform(_ command: Command) async {
        switch command {
        case .setModel(let directory):
            self.directory = directory
            transcriber = nil
        case .readWaitingSounds:
            await readWaitingSounds()
        case .letGoOfModel(let generation):
            if generation == self.generation { transcriber = nil }
        case .drain(let continuation):
            continuation.resume()
        }
    }

    private func readWaitingSounds() async {
        guard let directory else { return }
        generation += 1
        defer { scheduleLettingGo() }
        while let sounds = try? await library.soundsAwaitingText(limit: Self.batchSize), !sounds.isEmpty {
            if transcriber == nil {
                do {
                    transcriber = try await loadTranscriber(directory)
                } catch {
                    Self.logger.error("Could not load the transcription model: \(error.localizedDescription)")
                    return
                }
            }
            guard let transcriber else { return }
            for sound in sounds { await read(sound, with: transcriber) }
        }
    }

    private func scheduleLettingGo() {
        let generation = generation
        Task { [commands, clock] in
            try? await clock.sleep(for: Self.idleTime)
            commands.yield(.letGoOfModel(generation: generation))
        }
    }

    private func read(_ sound: SoundRecord, with transcriber: any Transcriber) async {
        let url = library.location.soundURL(relativePath: sound.relativePath)
        var heard: [HeardSpeech] = []
        var isComplete = true
        do {
            for track in SoundTrack.allCases {
                let samples = try await SoundFileReader.samples(of: track, in: url)
                let (speech, complete) = await speech(in: samples, of: track, startingAt: sound.startDate, with: transcriber)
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

    /// What was said on one track, and whether every window of it was read.
    private func speech(
        in samples: [Float], of track: SoundTrack, startingAt startDate: Date, with transcriber: any Transcriber
    ) async -> ([HeardSpeech], Bool) {
        let rate = Double(SoundTrack.sampleRate)
        let (windows, isComplete) = await Self.transcribe(samples, with: transcriber, on: clock)
        let heard = windows.map { window, text in
            HeardSpeech(
                track: track, startDate: startDate.addingTimeInterval(Double(window.lowerBound) / rate),
                endDate: startDate.addingTimeInterval(Double(window.upperBound) / rate), text: text
            )
        }
        return (heard, isComplete)
    }

    /// The windows of `samples` in which something was said, with what was said, and whether
    /// every window was read. `clock` measures the time limit of a window.
    nonisolated static func transcribe(
        _ samples: [Float], with transcriber: any Transcriber, on clock: any Clock<Duration> = ContinuousClock()
    ) async -> (windows: [(range: Range<Int>, text: String)], isComplete: Bool) {
        var written: [(range: Range<Int>, text: String)] = []
        var isComplete = true
        for window in TranscriptionWindows.windows(of: samples) {
            let audio = Array(samples[window])
            do {
                var text = try await TimeLimit.run(windowTimeLimit, on: clock) {
                    try await transcriber.transcribe(audio, avoidingRepetition: false)
                }
                if RepetitionCheck.isLooping(text) {
                    text = try await TimeLimit.run(windowTimeLimit, on: clock) {
                        try await transcriber.transcribe(audio, avoidingRepetition: true)
                    }
                    if RepetitionCheck.isLooping(text) {
                        Self.logger.notice("A window of sound gave text that repeats itself; it is left out")
                        continue
                    }
                }
                if !text.isEmpty { written.append((window, text)) }
            } catch {
                Self.logger.notice("A window of sound was not written down: \(String(describing: error))")
                isComplete = false
            }
        }
        return (written, isComplete)
    }
}
