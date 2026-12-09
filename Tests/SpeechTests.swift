import AVFoundation
import Foundation
import Testing
@testable import App

/// What was heard, in the library: sounds, the speech written down from them, and how both
/// are found, kept and deleted.
@Suite struct SpeechTests {
    private func makeLibrary() throws -> (library: Library, location: LibraryLocation) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "SpeechTests-\(UUID().uuidString)")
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

    @Test func heardSpeechIsFoundAndReplaced() async throws {
        let (library, location) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: location.directory) }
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

    @Test func soundsGoWithTheRecordingsTheyBelongTo() async throws {
        let (library, location) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: location.directory) }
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

    /// Engines that answer from a script, to test the order of the work without models.
    private struct ScriptedEngines: SpeechFinder, Transcriber {
        let texts: @Sendable (Int, Bool) -> String
        func speech(in samples: [Float], longest: Int) async throws -> [Range<Int>] {
            // Speech wherever the sound is loud, one stretch per loud second.
            stride(from: 0, to: samples.count, by: SoundTrack.sampleRate).compactMap { second in
                let range = second..<min(second + SoundTrack.sampleRate, samples.count)
                return (samples[range].map(abs).max() ?? 0) > 0.1 ? range : nil
            }
        }
        func transcribe(_ samples: [Float], avoidingRepetition: Bool) async throws -> String {
            texts(samples.count, avoidingRepetition)
        }
    }

    @Test func theIndexerWritesDownSoundsAndLeavesOutLoops() async throws {
        let (library, location) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: location.directory) }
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
        // Two loud seconds, a pause and one more: one piece, since all of it fits a window.
        try await record([true, true, false, true], track: .microphone)
        // A sound whose text loops, also when decoded against loops: it is left out.
        try await record([false, true], track: .system)
        let engines = ScriptedEngines { count, _ in
            count > rate * 2 ? "Words from the microphone." : String(repeating: "la la la ", count: 30)
        }
        let indexer = SpeechIndexer(library: library) { _ in SpeechIndexer.Engines(finder: engines, transcriber: engines) }
        indexer.setModel(location.directory)
        await indexer.drain()

        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(spans.count == 1)
        let span = try #require(spans.first)
        #expect(span.identifier == SoundTrack.microphone.rawValue)
        #expect(abs(span.startDate.timeIntervalSince(start)) < 0.1)
        #expect(abs((span.endDate ?? start).timeIntervalSince(start) - 4) < 0.1)
    }

    /// Runs the real models over a manifest of test recordings, through the app's own path:
    /// each recording is encoded as the recorder stores it, read back, split by the speech
    /// finder and written down. Each line of the manifest names a WAV file (`path`) and an
    /// `id`; each line of the output gives the `id`, the `text` and the seconds `taken`.
    /// Set `TEST_RUNNER_TRANSCRIPTION_MODEL_DIRECTORY` to the folder that holds the models,
    /// `TEST_RUNNER_TRANSCRIPTION_MANIFEST` and `TEST_RUNNER_TRANSCRIPTION_OUTPUT`; the
    /// models and recordings are too large to keep with the tests.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRANSCRIPTION_MODEL_DIRECTORY"] != nil))
    func theModelWritesDownRecordings() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_MODEL_DIRECTORY"]))
        let manifest = try String(contentsOf: URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_MANIFEST"])), encoding: .utf8)
        let output = URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_OUTPUT"]))
        let folder = FileManager.default.temporaryDirectory.appending(path: "SpeechTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let engines = try await SpeechIndexer.loadStandardEngines(directory)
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
            let (pieces, isComplete) = await SpeechIndexer.transcribe(samples, with: engines)
            let taken = ContinuousClock.now - clock
            let result: [String: Any] = [
                "id": id, "set": item["set"] ?? "", "seconds": item["seconds"] ?? 0, "complete": isComplete,
                "taken": Double(taken.components.seconds) + Double(taken.components.attoseconds) / 1e18,
                "text": pieces.map(\.text).joined(separator: " "),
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
