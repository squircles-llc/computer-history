import AVFoundation
import Foundation
import Testing
@testable import App

/// What was heard, in the library: sounds, the speech written down from them, and how both
/// are found, kept and deleted.
@Suite(.temporaryFolder) struct SpeechTests {
    private func makeLibrary() throws -> (library: Library, location: LibraryLocation) {
        let directory = TemporaryFolder.current.appending(path: "SpeechTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        return (try Library(location: location), location)
    }

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A frame a minute before `start`, so that heard speech has a moment to show.
    private func insertFrame(in library: Library) async throws {
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(frontWindow(
            id: 1, bundleID: "a", appName: "A", windowTitle: nil, url: nil, displayID: 1, startDate: start, endDate: nil
        ))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
    }

    @Test(.timeLimit(.minutes(1))) func heardSpeechIsFoundAndReplaced() async throws {
        let (library, _) = try makeLibrary()
        try await insertFrame(in: library)
        let sound = try await library.beginSound(at: start.addingTimeInterval(10))
        #expect(try await library.unendedSounds().map(\.id) == [sound.id])
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(70), byteCount: 1000)
        #expect(try await library.soundsAwaitingText(limit: 10).map(\.id) == [sound.id])

        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let heard = [
            HeardSpeech(
                track: .microphone, startDate: start.addingTimeInterval(12), endDate: start.addingTimeInterval(20),
                text: "The quarterly budget review moves to Thursday."
            ),
            HeardSpeech(
                track: .system, startDate: start.addingTimeInterval(30), endDate: start.addingTimeInterval(40),
                text: "会议改到星期四下午三点。"
            ),
        ]
        try await library.setSpeech(heard, forSound: sound.id, deviceID: deviceID, model: "test", source: "test", state: .read)
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        let spans = try await library.spans(from: start, to: start.addingTimeInterval(100), kinds: [SpanRecord.speechKind])
        #expect(spans.map(\.identifier) == ["microphone", "system"])

        let found = try await library.search(SearchQuery(text: "budget thursday"))
        #expect(found.map(\.frame.id) == [1])

        // Reading the sound again replaces what it said; the old text is gone from search.
        try await library.setSpeech(
            [HeardSpeech(track: .microphone, startDate: start.addingTimeInterval(12), endDate: start.addingTimeInterval(20), text: "Lunch at noon.")],
            forSound: sound.id, deviceID: deviceID, model: "test", source: "test", state: .read
        )
        #expect(try await library.search(SearchQuery(text: "budget")).isEmpty)
        #expect(try await library.search(SearchQuery(text: "lunch")).map(\.frame.id) == [1])
    }

    @Test(.timeLimit(.minutes(1))) func soundsGoWithTheRecordingsTheyBelongTo() async throws {
        let (library, location) = try makeLibrary()
        let old = try await library.beginSound(at: start)
        let oldURL = location.soundURL(relativePath: old.relativePath)
        try FileManager.default.createDirectory(at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: oldURL)
        try await library.endSound(id: old.id, at: start.addingTimeInterval(60), byteCount: 1)
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        try await library.setSpeech(
            [HeardSpeech(track: .system, startDate: start, endDate: start.addingTimeInterval(5), text: "an old sentence")],
            forSound: old.id, deviceID: deviceID, model: "test", source: "test", state: .read
        )
        let recent = try await library.beginSound(at: start.addingTimeInterval(86_400))
        try await library.endSound(id: recent.id, at: start.addingTimeInterval(86_460), byteCount: 1)
        #expect(try await library.statistics().earliestDate == start)

        try await library.purge(before: start.addingTimeInterval(3600))
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind]).isEmpty)
        #expect(try await library.statistics().earliestDate == start.addingTimeInterval(86_400))

        // Speech stored for a sound deleted meanwhile is not stored.
        try await library.setSpeech(
            [HeardSpeech(track: .system, startDate: start, endDate: start.addingTimeInterval(5), text: "late")],
            forSound: old.id, deviceID: deviceID, model: "test", source: "test", state: .read
        )
        #expect(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind]).isEmpty)

        try await library.deleteAll()
        #expect(try await library.statistics().earliestDate == nil)
        #expect(!FileManager.default.fileExists(atPath: location.soundsDirectory.path))
    }

    /// A transcriber that answers from a script, to test the order of the work without models.
    private struct ScriptedTranscriber: Transcriber {
        let transcripts: @Sendable (Int) -> Transcript
        func transcribe(_ samples: [Float]) async throws -> Transcript {
            transcripts(samples.count)
        }
    }

    @Test func eachSentenceIsPlacedAtItsWords() {
        let english = Transcript(
            text: "Words from the microphone. And more, said slowly.",
            words: [
                .init(text: "Words", start: 0.2, end: 0.5), .init(text: "from", start: 0.5, end: 0.7),
                .init(text: "the", start: 0.7, end: 0.8), .init(text: "microphone.", start: 0.8, end: 1.8),
                .init(text: "And", start: 3.1, end: 3.2), .init(text: "more,", start: 3.2, end: 3.5),
                .init(text: "said", start: 3.5, end: 3.6), .init(text: "slowly.", start: 3.6, end: 3.9),
            ]
        )
        #expect(english.sentences == [
            .init(text: "Words from the microphone.", time: 0.2...1.8), .init(text: "And more, said slowly.", time: 3.1...3.9),
        ])
        // Without spaces, each word is a piece of the text; a sentence with no timed word has no time.
        let chinese = Transcript(
            text: "会议改到星期四。好的。我们再谈。",
            words: [
                .init(text: "会议", start: 1, end: 1.4), .init(text: "改到", start: 1.4, end: 1.8), .init(text: "星期四", start: 1.8, end: 2.5),
                .init(text: "我们", start: 6, end: 6.3), .init(text: "再谈", start: 6.3, end: 6.9),
            ]
        )
        #expect(chinese.sentences == [
            .init(text: "会议改到星期四。", time: 1...2.5), .init(text: "好的。", time: nil), .init(text: "我们再谈。", time: 6...6.9),
        ])
        #expect(Transcript(text: "", words: []).sentences.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func theIndexerWritesDownEachSentenceAtItsWords() async throws {
        let (library, location) = try makeLibrary()
        let rate = SoundTrack.sampleRate
        func record(_ seconds: [Bool], track: SoundTrack) async throws {
            let sound = try await library.beginSound(at: start)
            let writer = try SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
            for isLoud in seconds {
                let samples = (0..<rate).map { Float(sin(Double($0) * 0.3)) * (isLoud ? 0.5 : 0) }
                try await writer.append([track: samples])
            }
            try await library.endSound(id: sound.id, at: start.addingTimeInterval(Double(seconds.count)), byteCount: await writer.finish())
        }
        // Two loud seconds, a pause and one more: one window, since all of it fits one. The
        // other track holds only zeros, after the file's encoding too, and is not read.
        try await record([true, true, false, true], track: .microphone)
        // A sound on the other track. Its text is kept as the model writes it, repeats too, and
        // with no word timed it is placed over its whole window.
        try await record([false, true], track: .system)
        let microphone = Transcript(
            text: "Words from the microphone. And more.",
            words: [
                .init(text: "Words", start: 0.2, end: 0.5), .init(text: "from", start: 0.5, end: 0.7),
                .init(text: "the", start: 0.7, end: 0.8), .init(text: "microphone.", start: 0.8, end: 1.8),
                .init(text: "And", start: 3.1, end: 3.4), .init(text: "more.", start: 3.4, end: 3.9),
            ]
        )
        let system = Transcript(text: String(repeating: "la la la ", count: 30), words: [])
        let transcriber = ScriptedTranscriber { count in count > rate * 2 ? microphone : system }
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in transcriber }
        indexer.setModel(location.directory)
        await indexer.drain()

        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        let placed = spans.map {
            ($0.identifier ?? "", $0.startDate.timeIntervalSince(start), ($0.endDate ?? start).timeIntervalSince(start))
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        let expected = [
            (SoundTrack.microphone.rawValue, 0.2, 1.8), (SoundTrack.microphone.rawValue, 3.1, 3.9), (SoundTrack.system.rawValue, 0, 2),
        ].sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        #expect(placed.count == expected.count)
        for (span, wanted) in zip(placed, expected) {
            #expect(span.0 == wanted.0)
            #expect(abs(span.1 - wanted.1) < 0.01 && abs(span.2 - wanted.2) < 0.01)
        }
    }

    /// Runs the real models over a manifest of test recordings, through the app's own path:
    /// each recording is encoded as the recorder stores it, read back, cut into the model's
    /// windows and written down. Each line of the manifest names a WAV file (`path`) and an
    /// `id`; each line of the output gives the `id`, the `text`, the `words` with their times
    /// in seconds from the recording's start, and the seconds `taken`.
    /// Set `TEST_RUNNER_TRANSCRIPTION_MODEL_DIRECTORY` to the folder that holds the models,
    /// `TEST_RUNNER_TRANSCRIPTION_MANIFEST` and `TEST_RUNNER_TRANSCRIPTION_OUTPUT`; the
    /// models and recordings are too large to keep with the tests.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["TRANSCRIPTION_MODEL_DIRECTORY"] != nil))
    func theModelWritesDownRecordings() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_MODEL_DIRECTORY"]))
        let manifest = try String(contentsOf: URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_MANIFEST"])), encoding: .utf8)
        let output = URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_OUTPUT"]))
        let folder = TemporaryFolder.current.appending(path: "SpeechTests-\(UUID().uuidString)")
        let transcriber = try await SpeechIndexer.loadStandardTranscriber(directory)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let results = try FileHandle(forWritingTo: output)
        defer { try? results.close() }
        for line in manifest.split(separator: "\n") {
            let item = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let id = try #require(item["id"] as? String)
            let recording = try Self.samples(of: URL(fileURLWithPath: try #require(item["path"] as? String)))
            let url = folder.appending(path: "\(id).m4a")
            let writer = try SoundFileWriter(url: url)
            for second in stride(from: 0, to: recording.count, by: SoundTrack.sampleRate) {
                try await writer.append([.microphone: Array(recording[second..<min(second + SoundTrack.sampleRate, recording.count)])])
            }
            _ = await writer.finish()
            let samples = try await SoundFileReader.samples(of: .microphone, in: url)
            let clock = ContinuousClock.now
            let (windows, isComplete) = await SpeechIndexer.transcribe(samples, with: transcriber)
            let taken = ContinuousClock.now - clock
            let result: [String: Any] = [
                "id": id, "set": item["set"] ?? "", "seconds": item["seconds"] ?? 0, "complete": isComplete,
                "taken": Double(taken.components.seconds) + Double(taken.components.attoseconds) / 1e18,
                "text": windows.map(\.transcript.text).joined(separator: " "),
                "words": windows.flatMap { window, transcript in
                    let start = Double(window.lowerBound) / Double(SoundTrack.sampleRate)
                    return transcript.words.map { ["word": $0.text, "start": start + $0.start, "end": start + $0.end] as [String: Any] }
                },
            ]
            // Each result is written as it comes, so that a long run can be read while it goes.
            try results.write(contentsOf: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) + Data("\n".utf8))
        }
    }

    /// The samples of a mono WAV file at the rate the recorder stores.
    private static func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        #expect(file.processingFormat.sampleRate == Double(SoundTrack.sampleRate))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}
