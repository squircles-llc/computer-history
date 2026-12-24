import AVFoundation
import Foundation
import Synchronization
import Testing
import os
@testable import App

/// What was heard, in the library: sounds, the speech transcribed from them, and how both
/// are found, kept and deleted.
@Suite(.temporaryFolder) struct SpeechTests {
    private func makeLibrary(commitInterval: Duration? = Library.standardCommitInterval) throws -> (library: Library, location: LibraryLocation) {
        let directory = TemporaryFolder.current.appending(path: "SpeechTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        return (try Library(location: location, commitInterval: commitInterval), location)
    }

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A frame at `start`, so that heard speech has a moment to show.
    private func insertFrame(in library: Library) async throws {
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(frontWindow(
            id: 1, bundleID: "a", appName: "A", windowTitle: nil, url: nil, displayID: 1, startDate: start, endDate: nil
        ))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
    }

    @Test(.timeLimit(.minutes(1))) func heardSpeechIsFoundAndReplacedWindowByWindow() async throws {
        let (library, _) = try makeLibrary()
        try await insertFrame(in: library)
        try await library.prepareSpeech(for: testSpeechProvenance)
        let sound = try await library.beginSound(.microphone, at: start.addingTimeInterval(10))
        let played = try await library.beginSound(.application("com.example.call"), at: start.addingTimeInterval(10))
        #expect(try await library.unendedSounds().map(\.id) == [sound.id, played.id])
        // A sound waits to be transcribed while it is still being recorded; what was played first.
        #expect(try await library.soundsAwaitingText(limit: 10).map(\.id) == [played.id, sound.id])

        let rate = SoundTrack.sampleRate
        let deviceID = try await library.deviceID(identifier: "test-device", model: "Test")
        func store(_ speech: [HeardSpeech], track: SoundTrack, seconds: Range<Int>, provenance: Provenance = testSpeechProvenance) async throws -> Bool {
            try await library.setSpeech(
                speech, in: (seconds.lowerBound * rate)..<(seconds.upperBound * rate),
                of: track == .microphone ? sound : played, deviceID: deviceID, provenance: provenance, source: "test"
            )
        }
        #expect(try await store(
            [HeardSpeech(startDate: start.addingTimeInterval(12), endDate: start.addingTimeInterval(20), text: "The quarterly budget review moves to Thursday.")],
            track: .microphone, seconds: 0..<30
        ))
        #expect(try await store(
            [HeardSpeech(startDate: start.addingTimeInterval(45), endDate: start.addingTimeInterval(50), text: "Budget slides attached.")],
            track: .microphone, seconds: 30..<60
        ))
        #expect(try await store(
            [HeardSpeech(startDate: start.addingTimeInterval(30), endDate: start.addingTimeInterval(40), text: "会议改到星期四下午三点。")],
            track: played.track, seconds: 0..<60
        ))
        #expect(try await library.transcribedEnd(ofSound: sound.id) == 60 * rate)
        #expect(try await library.transcribedEnd(ofSound: played.id) == 60 * rate)
        // Each sentence says its track, and what an app played says the app.
        let spans = try await library.spans(from: start, to: start.addingTimeInterval(100), kinds: [SpanRecord.speechKind])
        #expect(spans.map(\.identifier) == ["microphone", "application", "microphone"])
        #expect(spans[1].value.contains(#""bundleID":"com.example.call""#))
        #expect(try await library.playedSpeech(from: start, to: start.addingTimeInterval(100)) == ["会议改到星期四下午三点。"])
        #expect(try await library.search(SearchQuery(text: "budget thursday")).map(\.frame?.id) == [1])

        // Transcribing a window again replaces what was said in it on its track, and nothing
        // else; the old text is gone from search.
        #expect(try await store(
            [HeardSpeech(startDate: start.addingTimeInterval(12), endDate: start.addingTimeInterval(20), text: "Lunch at noon.")],
            track: .microphone, seconds: 0..<30
        ))
        #expect(try await library.search(SearchQuery(text: "thursday")).isEmpty)
        #expect(try await library.search(SearchQuery(text: "lunch")).map(\.frame?.id) == [1])
        #expect(try await library.search(SearchQuery(text: "slides")).map(\.frame?.id) == [1])

        // Speech from other models than the library's is not stored.
        let other = Provenance(identifier: "other", digest: testSpeechProvenance.digest, processingVersion: 1)
        #expect(try await !store([], track: .microphone, seconds: 0..<30, provenance: other))
        #expect(try await library.search(SearchQuery(text: "lunch")).map(\.frame?.id) == [1])

        // Once complete and transcribed to its end, it waits no more.
        for heard in [sound, played] {
            try await library.endSound(id: heard.id, at: start.addingTimeInterval(70), byteCount: 1000)
            #expect(try await library.setTextState(.read, forSound: heard, provenance: testSpeechProvenance))
        }
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)

        // New models transcribe every sound again from its start; what was said stays until
        // its window is transcribed again.
        try await library.prepareSpeech(for: other)
        #expect(try await library.soundsAwaitingText(limit: 10).map(\.id) == [played.id, sound.id])
        #expect(try await library.transcribedEnd(ofSound: sound.id) == 0)
        #expect(try await library.search(SearchQuery(text: "lunch")).map(\.frame?.id) == [1])
    }

    @Test(.timeLimit(.minutes(1))) func theMomentSaysWhetherItsSoundWasTranscribed() async throws {
        let (library, _) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let sound = try await library.beginSound(.microphone, at: start)
        let rate = SoundTrack.sampleRate
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        for seconds in [0..<30, 30..<60] {
            try await library.setSpeech(
                [], in: (seconds.lowerBound * rate)..<(seconds.upperBound * rate),
                of: sound, deviceID: deviceID, provenance: testSpeechProvenance, source: "test"
            )
        }
        func state(at seconds: TimeInterval) async throws -> TextState? {
            try await library.moment(at: start.addingTimeInterval(seconds)).sounds.first?.textState
        }
        // Transcribed where its windows are; not yet past them, while the sound is still being recorded.
        #expect(try await state(at: 10) == .read)
        #expect(try await state(at: 40) == .read)
        #expect(try await state(at: 70) == .notRead)
        // A sound whose file cannot be read could not be transcribed anywhere.
        try await library.setTextState(.unreadable, forSound: sound, provenance: testSpeechProvenance)
        #expect(try await state(at: 10) == .unreadable)
    }

    @Test(.timeLimit(.minutes(1))) func soundsGoWithTheRecordingsTheyBelongTo() async throws {
        let (library, location) = try makeLibrary()
        let old = try await library.beginSound(.microphone, at: start)
        let oldURL = location.soundURL(relativePath: old.relativePath)
        try FileManager.default.createDirectory(at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: oldURL)
        try await library.endSound(id: old.id, at: start.addingTimeInterval(60), byteCount: 1)
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        try await library.storeTestSpeech(
            [HeardSpeech(startDate: start, endDate: start.addingTimeInterval(5), text: "an old sentence")],
            forSound: old.id, deviceID: deviceID
        )
        let recent = try await library.beginSound(.microphone, at: start.addingTimeInterval(86_400))
        try await library.endSound(id: recent.id, at: start.addingTimeInterval(86_460), byteCount: 1)
        #expect(try await library.statistics().earliestDate == start)

        try await library.purge(before: start.addingTimeInterval(3600)).requireComplete()
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind]).isEmpty)
        #expect(try await library.statistics().earliestDate == start.addingTimeInterval(86_400))

        // Speech stored for a sound deleted meanwhile is not stored.
        #expect(try await !library.setSpeech(
            [HeardSpeech(startDate: start, endDate: start.addingTimeInterval(5), text: "late")],
            in: 0..<SoundTrack.sampleRate, of: old, deviceID: deviceID,
            provenance: testSpeechProvenance, source: "test"
        ))
        #expect(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind]).isEmpty)

        try await library.deleteAll().requireComplete()
        #expect(try await library.statistics().earliestDate == nil)
        let left = FileManager.default.enumerator(at: location.soundsDirectory, includingPropertiesForKeys: [.isRegularFileKey])?
            .compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true } ?? []
        #expect(left.isEmpty)
    }

    private struct HeldTranscriber: Transcriber {
        let held: TestSuspension

        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            await held.suspendOnce()
            return Transcript(text: "Old speech.", words: [.init(text: "Old", start: 0.2, end: 0.4)])
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aLateTranscriptAndItsFailureCannotClaimAReusedSoundID(all: Bool) async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let sound = try await library.beginSound(.system, at: start)
        let writer = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
        let samples = (0..<(2 * SoundTrack.sampleRate)).map { Float(sin(Double($0) * 0.3)) * 0.5 }
        try await writer.append(samples)
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(2), byteCount: await writer.finish())
        let held = TestSuspension()
        defer { held.release() }
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: HeldTranscriber(held: held), echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        let reading = Task { await indexer.readWaitingSounds(shouldDefer: { false }) }
        try await held.waitForArrival(during: reading)
        if all { try await library.deleteAll().requireComplete() }
        else { try await library.purge(before: start.addingTimeInterval(3)).requireComplete() }
        await indexer.discardDeletedSounds()
        let next = try await library.beginSound(.system, at: start)
        #expect(next.id == sound.id && next.relativePath != sound.relativePath)
        held.release()
        _ = await reading.value
        #expect(try await !library.setTextState(.unreadable, forSound: sound, provenance: testSpeechProvenance))
        #expect(try await !library.setTextState(.read, forSound: sound, provenance: testSpeechProvenance))
        #expect(try await library.soundAwaitingText(id: next.id)?.relativePath == next.relativePath)
        #expect(try await library.transcribedEnd(ofSound: next.id) == 0)
        #expect(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind]).isEmpty)
        try await library.close()
    }

    /// A transcriber that answers from a script, to test the order of the work without models.
    private struct ScriptedTranscriber: Transcriber {
        let transcripts: @Sendable (Int) -> Transcript
        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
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
            let samples = seconds.flatMap { isLoud in (0..<rate).map { Float(sin(Double($0) * 0.3)) * (isLoud ? 0.5 : 0) } }
            try await library.recordTestSound(track, at: start, samples: samples)
        }
        // Two loud seconds, a pause and one more: one window, since all of it fits one.
        try await record([true, true, false, true], track: .microphone)
        // What an app played. Its text is kept as the model writes it, repeats too, and with no
        // word timed it is placed over its whole window. The microphone does not repeat it, so
        // its text is kept as heard.
        try await record([false, true], track: .application("com.example.player"))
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
        try await library.prepareSpeech(for: testSpeechProvenance)
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        _ = await indexer.readWaitingSounds(shouldDefer: { false })

        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        let placed = spans.map {
            ($0.identifier ?? "", $0.startDate.timeIntervalSince(start), ($0.endDate ?? start).timeIntervalSince(start), $0.resolution)
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        // A sentence placed at its words is exact; one placed over its window is as approximate
        // as the window is long.
        let expected = [
            ("microphone", 0.2, 1.8, 0.0), ("microphone", 3.1, 3.9, 0), ("application", 0, 2, 2),
        ].sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        #expect(placed.count == expected.count)
        for (span, wanted) in zip(placed, expected) {
            #expect(span.0 == wanted.0)
            #expect(abs(span.1 - wanted.1) < 0.01 && abs(span.2 - wanted.2) < 0.01 && abs(span.3 - wanted.3) < 0.01)
        }
    }

    /// The place in a sound moves on only with speech that is saved. A window whose speech is
    /// lost is transcribed again.
    @Test(.timeLimit(.minutes(1))) func speechThatCouldNotBeSavedIsTranscribedAgain() async throws {
        let (library, location) = try makeLibrary(commitInterval: .zero)
        try await library.prepareSpeech(for: testSpeechProvenance)
        let seconds = 90
        let samples = (0..<(seconds * SoundTrack.sampleRate)).map { Float(sin(Double($0) * 0.3)) * 0.5 }
        try await library.recordTestSound(.system, at: start, samples: samples)
        try await library.commit()
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TABLE uncommittable (id INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER refuse AFTER INSERT ON span WHEN NEW.kind = '\(SpanRecord.speechKind)' AND NEW.startDate = \(start.timeIntervalSince1970)
            BEGIN INSERT INTO uncommittable VALUES (-1); END
            """)
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(
                transcriber: ScriptedTranscriber { _ in Transcript(text: "Something was said.", words: []) },
                echoCanceller: EchoCancellationTests.MarkingCanceller()
            )
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        _ = await indexer.readWaitingSounds(shouldDefer: { false })
        try? await library.commit()
        try database.execute("DROP TRIGGER refuse")
        _ = await indexer.readWaitingSounds(shouldDefer: { false })

        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(spans.count > 1)
        #expect(spans.map(\.startDate).min() == start)
        let heard = spans.reduce(0) { $0 + ($1.endDate ?? $1.startDate).timeIntervalSince($1.startDate) }
        #expect(abs(heard - Double(seconds)) < 1)
        try await library.close()
    }

    /// Sound the recorder wrote is transcribed at background priority. When it still waits after
    /// `Lateness.patience`, the next notice raises the reading in work.
    @Test(.timeLimit(.minutes(1))) func recordedSoundThatWaitsTooLongIsReadAtUtilityPriority() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        try await library.recordTestSound(.system, at: start, samples: (0..<(2 * SoundTrack.sampleRate)).map { Float(sin(Double($0) * 0.3)) * 0.5 })
        let id = try #require(try await library.soundsAwaitingText(limit: 1).first?.id)
        let clock = TestClock()
        let (starts, started) = AsyncStream.makeStream(of: TaskPriority.self)
        let raised = Mutex<TaskPriority?>(nil)
        let indexer = SpeechIndexer(library: library, clock: clock) { _ in
            // The models load until the reading that needs them is raised.
            started.yield(Task.currentPriority)
            while Task.currentPriority == .background { try await Task.sleep(for: .milliseconds(1)) }
            raised.withLock { $0 = Task.currentPriority }
            return SpeechIndexer.Engines(
                transcriber: ScriptedTranscriber { _ in Transcript(text: "Something was said.", words: []) },
                echoCanceller: EchoCancellationTests.MarkingCanceller()
            )
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        indexer.readRecordedSound(id)
        for await priority in starts { #expect(priority == .background); break }
        let wait = Task { try await clock.sleep(for: Lateness.patience) }
        await clock.advance(by: Lateness.patience)
        try await wait.value
        indexer.readRecordedSound(id)
        while raised.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(1)) }
        #expect(raised.withLock { $0 } == .utility)
        await indexer.drain()
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        try await library.close()
    }

    /// Each track waits for itself: one that is read does not hide that another's window has
    /// failed for `Lateness.patience`.
    @Test(.timeLimit(.minutes(1))) func aSoundThatIsReadDoesNotHideOneThatFails() async throws {
        /// Fails on loud sound: at once, or when held, once the reading is raised.
        final class FailingTranscriber: Transcriber, Sendable {
            struct Failure: Error {}
            let isHeld = Mutex(false)
            let failures = Mutex<[TaskPriority]>([])
            let successes = Mutex(0)
            func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
                guard samples.contains(where: { $0 > 0.4 }) else {
                    successes.withLock { $0 += 1 }
                    return Transcript(text: "Something was said.", words: [])
                }
                while isHeld.withLock({ $0 }), Task.currentPriority == .background { try await Task.sleep(for: .milliseconds(1)) }
                failures.withLock { $0.append(Task.currentPriority) }
                throw Failure()
            }
        }
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        // Two sounds still being recorded, long enough to hold a window.
        var ids: [Int64] = [], writers: [SoundFileWriter] = []
        for (track, level) in [(SoundTrack.system, Float(0.5)), (.application("com.example.player"), 0.2)] {
            let sound = try await library.beginSound(track, at: start)
            let writer = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
            for second in 0..<90 {
                try await writer.append((0..<SoundTrack.sampleRate).map { Float(sin(Double(second * SoundTrack.sampleRate + $0) * 0.3)) * level })
            }
            ids.append(sound.id)
            writers.append(writer)
        }
        let clock = TestClock()
        let transcriber = FailingTranscriber()
        let indexer = SpeechIndexer(library: library, clock: clock) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        indexer.readRecordedSound(ids[0])
        await indexer.drain()
        let failed = transcriber.failures.withLock { $0.count }
        #expect(failed > 0)
        indexer.readRecordedSound(ids[1])
        await indexer.drain()
        #expect(transcriber.successes.withLock { $0 } > 0)

        await clock.advance(by: Lateness.patience)
        transcriber.isHeld.withLock { $0 = true }
        indexer.readRecordedSound(ids[0])
        while transcriber.failures.withLock({ $0.count }) == failed { try await Task.sleep(for: .milliseconds(1)) }
        #expect(transcriber.failures.withLock { $0.last } == .utility)
        await indexer.drain()
        for writer in writers { _ = try await writer.finish() }
        try await library.close()
    }

    /// A transcriber caught in a loop until it draws its tokens at 0.4 or above.
    private final class LoopingTranscriber: Transcriber, Sendable {
        let temperatures = OSAllocatedUnfairLock(initialState: [Float]())
        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            temperatures.withLock { $0.append(temperature) }
            guard temperature < 0.4 else {
                return Transcript(text: "Numbers, numbers.", words: [.init(text: "Numbers,", start: 0.5, end: 0.9)], averageLogProbability: -0.3)
            }
            return Transcript(text: [String](repeating: "Numbers,", count: 120).joined(separator: " "), words: [], averageLogProbability: -0.2)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aWindowWhoseTextLoopsIsDecodedAgain() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try await library.recordTestSound(.microphone, at: start, samples: (0..<(2 * SoundTrack.sampleRate)).map { Float(sin(Double($0) * 0.3)) * 0.5 })
        let transcriber = LoopingTranscriber()
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        _ = await indexer.readWaitingSounds(shouldDefer: { false })

        #expect(transcriber.temperatures.withLock { $0 } == [0, 0.2, 0.4])
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(spans.count == 1)
        #expect(try await library.moment(at: start.addingTimeInterval(1)).speech.map { $0.text.passages.map(\.text).joined() } == ["Numbers, numbers."])
    }

    /// A transcriber that is given, in turn, the Mac's track when it holds sound, the
    /// microphone as heard, what this app played, and the microphone cleaned: the Mac's words,
    /// then twice the words played back, then what someone in the room said. It writes nothing
    /// for silence and counts the times it was asked.
    private final class PlaybackTranscriber: Transcriber, Sendable {
        static let macWords = "One two three four five six seven."
        static let playedWords = "Green river bridge."
        static let roomWords = "Someone in the room spoke."
        let count = OSAllocatedUnfairLock(initialState: 0)
        private let turns: [String]
        private let turn = OSAllocatedUnfairLock(initialState: 0)

        init(macSpeaks: Bool) {
            turns = (macSpeaks ? [Self.macWords] : []) + [Self.playedWords, Self.playedWords, Self.roomWords]
        }

        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            count.withLock { $0 += 1 }
            guard samples.contains(where: { abs($0) > 0.001 }) else { return Transcript(text: "", words: []) }
            let text = turn.withLock { turn in
                defer { turn += 1 }
                return turns[min(turn, turns.count - 1)]
            }
            // Said where this app played, which the canceller ran over.
            return Transcript(text: text, words: [.init(text: String(text.prefix { $0 != " " }), start: 5, end: 5.2)])
        }
    }

    /// Records 12 s: this app plays noise from 2 s to 8 s, and the microphone hears it at half
    /// its level 150 ms later; without it, the microphone hears the same sound from elsewhere.
    /// With `macSpeaks`, the Mac plays a tone throughout, which the microphone does not hear.
    private func playbackHeard(appPlayed: Bool, macSpeaks: Bool) async throws -> (SpanRecord, PlaybackTranscriber, Library) {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let rate = SoundTrack.sampleRate
        let count = 12 * rate
        let noise = EchoCancellationTests.noise(count: count, seed: 11)
        let played = (0..<count).map { $0 >= 2 * rate && $0 < 8 * rate ? noise[$0] * 0.3 : 0 }
        let microphone = (0..<count).map { $0 >= 2_400 ? played[$0 - 2_400] / 2 : 0 }
        let system = (0..<count).map { macSpeaks ? Float(sin(Double($0) * 0.05)) * 0.5 : 0 }
        if macSpeaks { try await library.recordTestSound(.system, at: start, samples: system) }
        if appPlayed { try await library.recordTestSound(.played, at: start, samples: played) }
        try await library.recordTestSound(.microphone, at: start, samples: microphone)
        let transcriber = PlaybackTranscriber(macSpeaks: macSpeaks)
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        #expect(await indexer.readWaitingSounds(shouldDefer: { false }))
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        return (try #require(spans.first { $0.identifier == SoundTrack.microphone.kind }), transcriber, library)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func whatTheMicrophoneHeardOfThisAppsPlaybackIsTakenOut(appPlayed: Bool) async throws {
        let (span, transcriber, library) = try await playbackHeard(appPlayed: appPlayed, macSpeaks: false)
        let value = try JSONDecoder().decode(SpeechValue.self, from: Data(span.value.utf8))
        // Only the microphone's speech is stored; what this app played is not transcribed as
        // sound of its own.
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(spans.map(\.identifier) == [SoundTrack.microphone.kind])
        let stored = try await library.moment(at: start).speech.filter { $0.track == .microphone }.map { $0.text.passages.map(\.text).joined() }
        if appPlayed {
            // The microphone repeats what this app played, so it is transcribed again from the
            // cleaned samples: as heard, what was played, and cleaned. The words played back
            // are not stored; what was said in the room is.
            #expect(stored == [PlaybackTranscriber.roomWords])
            #expect(value.echoCanceller == "marking")
            #expect(transcriber.count.withLock { $0 } == 3)
        } else {
            #expect(stored == [PlaybackTranscriber.playedWords])
            #expect(value.echoCanceller == nil)
            #expect(transcriber.count.withLock { $0 } == 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func wordsOfTheMacDoNotHideARepeatOfThisAppsPlayback() async throws {
        // The Mac's seven words over the same time are not in the microphone; the three this app
        // played are, so the window is cleaned all the same.
        let (_, _, library) = try await playbackHeard(appPlayed: true, macSpeaks: true)
        #expect(try await library.moment(at: start).speech.filter { $0.track == .system }.map { $0.text.passages.map(\.text).joined() } == [PlaybackTranscriber.macWords])
        let stored = try await library.moment(at: start).speech.filter { $0.track == .microphone }.map { $0.text.passages.map(\.text).joined() }
        #expect(stored == [PlaybackTranscriber.roomWords])
    }

    @Test(.timeLimit(.minutes(1))) func aFileOfTwoTracksIsTranscribed() async throws {
        // A file of the Mac's track and the microphone's, as files were before the track of
        // what this app played was kept.
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SpeechTests-\(UUID().uuidString)"))
        let tone = (0..<(3 * SoundTrack.sampleRate)).map { Float(sin(Double($0) * 0.3)) * 0.5 }
        _ = try await Library.recordEarlierFile(at: location, start: start, played: tone, heard: tone.reversed())
        let library = try Library(location: location)
        try await library.prepareSpeech(for: testSpeechProvenance)
        let transcriber = CountingTranscriber()
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        #expect(await indexer.readWaitingSounds(shouldDefer: { false }))
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(Set(spans.map(\.identifier)) == [SoundTrack.mixed.kind, SoundTrack.microphone.kind])
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
    }

    /// A transcriber that counts the windows it is given and says which each was, by its length.
    private final class CountingTranscriber: Transcriber, Sendable {
        let count = OSAllocatedUnfairLock(initialState: 0)
        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            count.withLock { $0 += 1 }
            return Transcript(text: "A window of \(samples.count) samples.", words: [.init(text: "A", start: 0.5, end: 0.6)])
        }
    }

    @Test(.timeLimit(.minutes(2))) func aSoundIsTranscribedWhileItIsRecordedAndAfterARestart() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let rate = SoundTrack.sampleRate
        let played = try await library.beginSound(.application("com.example.call"), at: start)
        let sound = try await library.beginSound(.microphone, at: start)
        let playedWriter = try await SoundFileWriter(url: location.soundURL(relativePath: played.relativePath))
        let writer = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
        // Speech played and heard, its level rising and falling, so that windows end in pauses.
        func write(seconds: Range<Int>) async throws {
            for second in seconds {
                let samples = (0..<rate).map { index in
                    let time = Double(second * rate + index) / Double(rate)
                    return Float(sin(time * 2 * .pi * 220) * abs(sin(time * .pi / 3))) * 0.3
                }
                try await playedWriter.append(samples)
                try await writer.append(samples.map { $0 / 2 })
            }
        }
        let transcriber = CountingTranscriber()
        func makeIndexer() -> SpeechIndexer {
            let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
                SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
            }
            indexer.setModel((location.directory, testSpeechProvenance))
            return indexer
        }

        // A hundred seconds recorded and the files still open: the windows their fragments on
        // disk settle are transcribed, of both sounds, while they go on; the microphones'
        // behind what was played, which must be known past where the microphones could hear it.
        try await write(seconds: 0..<100)
        let indexer = makeIndexer()
        indexer.readRecordedSound(sound.id)
        indexer.readRecordedSound(played.id)
        await indexer.drain()
        let systemEnd = try await library.transcribedEnd(ofSound: played.id)
        let microphoneEnd = try await library.transcribedEnd(ofSound: sound.id)
        #expect(systemEnd >= 50 * rate && systemEnd < 100 * rate)
        #expect(microphoneEnd > 0 && microphoneEnd <= systemEnd)
        let spansWhileOpen = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(spansWhileOpen.count >= 3)
        // The microphone says what the Mac played, so its windows are transcribed again cleaned.
        #expect(spansWhileOpen.contains { (try? JSONDecoder().decode(SpeechValue.self, from: Data($0.value.utf8)))?.echoCanceller == "marking" })
        #expect(try await library.soundsAwaitingText(limit: 10).map(\.id) == [played.id, sound.id])
        let countWhileOpen = transcriber.count.withLock { $0 }

        // The app stops; the recording goes on to its end; after a restart the reading goes on
        // from where it was, without transcribing a window again.
        try await write(seconds: 100..<130)
        try await library.endSound(id: played.id, at: start.addingTimeInterval(130), byteCount: await playedWriter.finish())
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(130), byteCount: await writer.finish())
        let restarted = makeIndexer()
        #expect(await restarted.readWaitingSounds(shouldDefer: { false }))
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        #expect(try await library.transcribedEnd(ofSound: played.id) == 130 * rate)
        #expect(try await library.transcribedEnd(ofSound: sound.id) == 130 * rate)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        let cleaned = spans.filter { (try? JSONDecoder().decode(SpeechValue.self, from: Data($0.value.utf8)))?.echoCanceller != nil }
        #expect(spans.count + cleaned.count == transcriber.count.withLock { $0 })
        #expect(spans.count > countWhileOpen)
        // Each window was transcribed once as heard, and once more cleaned where it repeated
        // the Mac: 130 s in windows of at most 35 s, each its own.
        for track in [played.track, .microphone] {
            let starts = spans.filter { $0.identifier == track.kind }.map(\.startDate)
            #expect(starts.count >= 4 && Set(starts).count == starts.count)
        }
    }

    /// A transcriber that notes the length of each window it is given, and at its first window
    /// does `atFirst`.
    private final class NotingTranscriber: Transcriber, Sendable {
        let counts = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let atFirst = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            let isFirst = counts.withLock { counts in
                counts.append(samples.count)
                return counts.count == 1
            }
            if isFirst { atFirst.withLock { $0 }?() }
            return Transcript(text: "A window.", words: [.init(text: "A", start: 0.5, end: 0.6)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func theSoundsThatWaitGiveWayToASoundJustWritten() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let rate = SoundTrack.sampleRate
        // Sounds that wait: two of 4 s each. And a sound of 6 s the recorder has just ended.
        func record(seconds: Int, at date: Date) async throws -> SoundRecord {
            let samples = (0..<(seconds * rate)).map { Float(sin(Double($0) * 2 * .pi * 220 / Double(rate))) * 0.3 }
            return try await library.recordTestSound(.system, at: date, samples: samples)
        }
        _ = try await record(seconds: 4, at: start)
        _ = try await record(seconds: 4, at: start.addingTimeInterval(100))
        let written = try await record(seconds: 6, at: start.addingTimeInterval(200))
        let transcriber = NotingTranscriber()
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        // The recorder's notice comes while the first of the sounds that wait is in work.
        transcriber.atFirst.withLock { $0 = { indexer.readRecordedSound(written.id) } }
        #expect(await indexer.readWaitingSounds(shouldDefer: { false }))
        // The window in work is finished, the sound just written comes next, and the reading
        // of the sounds that wait goes on after it.
        #expect(transcriber.counts.withLock { $0 } == [4 * rate, 6 * rate, 4 * rate])
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
    }

    /// A transcriber that notes the length of each window it is given and the priority it
    /// runs at, and at its first window does `atFirst` and waits for `release`.
    private final class PriorityTranscriber: Transcriber, Sendable {
        let windows = OSAllocatedUnfairLock<[(count: Int, priority: TaskPriority)]>(initialState: [])
        let atFirst = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            let isFirst = windows.withLock { windows in
                windows.append((samples.count, Task.currentPriority))
                return windows.count == 1
            }
            if isFirst, let atFirst = atFirst.withLock({ $0 }) { await atFirst() }
            return Transcript(text: "A window.", words: [.init(text: "A", start: 0.5, end: 0.6)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aRaiseReadsTheRecentSoundsFirstAtTheAskersPriority() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let rate = SoundTrack.sampleRate
        func record(seconds: Int, at date: Date) async throws {
            let sound = try await library.beginSound(.system, at: date)
            let writer = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
            let samples = (0..<(seconds * rate)).map { Float(sin(Double($0) * 2 * .pi * 220 / Double(rate))) * 0.3 }
            try await writer.append(samples)
            try await library.endSound(id: sound.id, at: date.addingTimeInterval(Double(seconds)), byteCount: await writer.finish())
        }
        // Two sounds that wait from long ago, and one of the last minutes.
        try await record(seconds: 4, at: start)
        try await record(seconds: 5, at: start.addingTimeInterval(100))
        try await record(seconds: 6, at: start.addingTimeInterval(10_000))
        let transcriber = PriorityTranscriber()
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        // Search opens while the first of the sounds that wait is in work, at background priority.
        let raise = OSAllocatedUnfairLock<Task<Int, Never>?>(initialState: nil)
        transcriber.atFirst.withLock {
            $0 = {
                let task = Task(priority: .userInitiated) { await indexer.raise(since: self.start.addingTimeInterval(5_000)) }
                raise.withLock { $0 = task }
                while !indexer.isRaised { await Task.yield() }
            }
        }
        let waiting = Task(priority: .background) { await indexer.readWaitingSounds(shouldDefer: { false }) }
        #expect(await waiting.value)
        // The sentences stored from the raise on: the window in work's and the recent sound's.
        #expect(try await #require(raise.withLock { $0 }).value == 2)
        // The window in work is finished, the recent sound comes next, at the priority of the
        // search, and the sounds that wait go on after it.
        let windows = transcriber.windows.withLock { $0 }
        #expect(windows.map(\.count) == [4 * rate, 6 * rate, 5 * rate])
        #expect(windows[1].priority >= .userInitiated)
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
    }

    /// A transcriber that writes what the Mac played for loud samples and what the user said
    /// for quiet ones, and counts what it is given.
    private final class LevelTranscriber: Transcriber, Sendable {
        let count = OSAllocatedUnfairLock(initialState: 0)
        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            count.withLock { $0 += 1 }
            let text = (samples.map(abs).max() ?? 0) > 0.2 ? "The Mac played this sentence aloud." : "The user said something else entirely."
            return Transcript(text: text, words: [.init(text: "The", start: 0.5, end: 0.6)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aMicrophoneThatDoesNotRepeatTheMacIsKeptAsHeard() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let rate = SoundTrack.sampleRate
        // The Mac plays throughout; the microphone, as with earphones, hears only the user.
        let played = (0..<(10 * rate)).map { Float(sin(Double($0) * 2 * .pi * 220 / Double(rate))) * 0.5 }
        let said = (0..<(10 * rate)).map { Float(sin(Double($0) * 2 * .pi * 150 / Double(rate))) * 0.1 }
        try await library.recordTestSound(.application("com.example.player"), at: start, samples: played)
        try await library.recordTestSound(.microphone, at: start, samples: said)
        let transcriber = LevelTranscriber()
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        _ = await indexer.readWaitingSounds(shouldDefer: { false })
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        // One window a sound, each transcribed once; the microphone's text is as heard.
        #expect(spans.count == 2 && transcriber.count.withLock { $0 } == 2)
        #expect(spans.allSatisfy { (try? JSONDecoder().decode(SpeechValue.self, from: Data($0.value.utf8)))?.echoCanceller == nil })
    }

    /// A transcriber that fails until it is let work, as while the Neural Engine is busy.
    private final class BusyTranscriber: Transcriber, Sendable {
        let isBusy = OSAllocatedUnfairLock(initialState: true)
        struct Busy: Error {}
        func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript {
            guard !isBusy.withLock({ $0 }) else { throw Busy() }
            return Transcript(text: "Said while the Mac was busy.", words: [.init(text: "Said", start: 0.5, end: 0.6)])
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aWaitingMicrophoneResumesWhenItsReferenceIsReady(waitForTime: Bool) async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let reference = try await library.beginSound(.application("com.example.call"), at: start)
        let samples = EchoCancellationTests.noise(count: 2 * SoundTrack.sampleRate, seed: 5)
        let microphone = try await library.recordTestSound(.microphone, at: start, samples: samples)
        let settled = SettledSound()
        if waitForTime { settled.set(start) }
        let indexer = SpeechIndexer(library: library, clock: TestClock(), settled: settled) { _ in
            SpeechIndexer.Engines(transcriber: CountingTranscriber(), echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        indexer.readRecordedSound(microphone.id)
        await indexer.drain()
        #expect(try await library.transcribedEnd(ofSound: microphone.id) == 0)
        // A bad reference never makes the microphone unreadable. Once its state and the
        // recorder's settled time have advanced, the microphone needs no write of its own.
        try await library.endSound(id: reference.id, at: start.addingTimeInterval(2), byteCount: 0)
        try await library.setTextState(.unreadable, forSound: reference, provenance: testSpeechProvenance)
        if waitForTime {
            settled.set(nil)
        } else {
            indexer.readRecordedSound(reference.id)
        }
        await indexer.drain()
        #expect(try await library.transcribedEnd(ofSound: microphone.id) == samples.count)
    }

    @Test(.timeLimit(.minutes(1))) func aWindowThatFailsIsTriedAgainLater() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let rate = SoundTrack.sampleRate
        let speech = (0..<(5 * rate)).map { Float(sin(Double($0) * 2 * .pi * 220 / Double(rate))) * 0.3 }
        let played = try await library.recordTestSound(.application("com.example.call"), at: start, samples: speech)
        let sound = try await library.recordTestSound(.microphone, at: start, samples: speech)
        let transcriber = BusyTranscriber()
        let indexer = SpeechIndexer(library: library, clock: TestClock()) { _ in
            SpeechIndexer.Engines(transcriber: transcriber, echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        _ = await indexer.readWaitingSounds(shouldDefer: { false })
        // Nothing was given up: the sound waits, and the waiting work is not done.
        #expect(try await library.transcribedEnd(ofSound: sound.id) == 0)
        #expect(try await library.soundsAwaitingText(limit: 10).map(\.id) == [played.id, sound.id])
        #expect(await !indexer.readWaitingSounds(shouldDefer: { false }))
        // Asked to stop, it tries nothing.
        transcriber.isBusy.withLock { $0 = false }
        #expect(await !indexer.readWaitingSounds(shouldDefer: { true }))
        #expect(try await library.transcribedEnd(ofSound: sound.id) == 0)
        // Once the Mac has room, the window is transcribed and the sound waits no more.
        #expect(await indexer.readWaitingSounds(shouldDefer: { false }))
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(spans.count == 2)
    }

    /// Models that cannot be loaded end the work that waits. They are tried again after a
    /// pause that grows, and at once when others are installed.
    @Test(.timeLimit(.minutes(1))) func modelsThatCannotBeLoadedAreTriedAgainAfterAPause() async throws {
        let (library, location) = try makeLibrary()
        try await library.prepareSpeech(for: testSpeechProvenance)
        let speech = [Float](repeating: 0.3, count: 5 * SoundTrack.sampleRate)
        for second in [0.0, 100] {
            _ = try await library.recordTestSound(.application("com.example.call"), at: start.addingTimeInterval(second), samples: speech)
        }
        let clock = TestClock()
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let isWhole = OSAllocatedUnfairLock(initialState: false)
        let indexer = SpeechIndexer(library: library, clock: clock) { _ in
            loads.withLock { $0 += 1 }
            guard isWhole.withLock({ $0 }) else { throw CocoaError(.fileReadCorruptFile) }
            return SpeechIndexer.Engines(transcriber: LevelTranscriber(), echoCanceller: EchoCancellationTests.MarkingCanceller())
        }
        indexer.setModel((location.directory, testSpeechProvenance))
        for (pause, count) in [(0, 1), (3, 1), (1, 2), (7, 2), (1, 3)] {
            clock.pass(.seconds(pause))
            #expect(await !indexer.readWaitingSounds(shouldDefer: { false }))
            #expect(loads.withLock { $0 } == count)
        }
        isWhole.withLock { $0 = true }
        #expect(await !indexer.readWaitingSounds(shouldDefer: { false }))
        indexer.setModel((location.directory, testSpeechProvenance))
        #expect(await indexer.readWaitingSounds(shouldDefer: { false }))
        #expect(loads.withLock { $0 } == 4)
        #expect(try await library.soundsAwaitingText(limit: 10).isEmpty)
    }

    /// Runs the real models through the app's own path over a manifest of recordings. Each is
    /// stored as the recorder stores its sounds, the microphones' and what the Mac played, a
    /// second at a time, and the indexer
    /// transcribes it while it is written, each time a fragment is on disk, and at its end.
    /// Each line of the manifest gives an `id`, a mono WAV file for the `microphone` and one for
    /// what the Mac played, `system`, which may be left out. Each line of the output gives the
    /// `id`, the `sentences` of each track with their times in seconds from the recording's
    /// start and the canceller that cleaned them, the seconds of each track transcribed before
    /// the recording ended (`whileOpen`), and the seconds `taken`.
    /// Set `TEST_RUNNER_TRANSCRIPTION_MODEL_DIRECTORY` to the folder that holds the models,
    /// `TEST_RUNNER_TRANSCRIPTION_MANIFEST` and `TEST_RUNNER_TRANSCRIPTION_OUTPUT`; the
    /// models and recordings are too large to keep with the tests.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["TRANSCRIPTION_MODEL_DIRECTORY"] != nil))
    func theModelsTranscribeRecordingsAsTheyAreRecorded() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_MODEL_DIRECTORY"]))
        let manifest = try String(contentsOf: URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_MANIFEST"])), encoding: .utf8)
        let output = URL(fileURLWithPath: try #require(environment["TRANSCRIPTION_OUTPUT"]))
        let (library, location) = try makeLibrary()
        let provenance = try await TranscriptionModel.provenance(in: directory)
        try await library.prepareSpeech(for: provenance)
        // A clock that does not move: no window is left for later however busy the Neural
        // Engine is, and the result is the models' whatever else runs on the Mac.
        let indexer = SpeechIndexer(library: library, clock: TestClock())
        indexer.setModel((directory, provenance))
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let results = try FileHandle(forWritingTo: output)
        defer { try? results.close() }
        let rate = SoundTrack.sampleRate
        for (index, line) in manifest.split(separator: "\n").enumerated() {
            let item = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let id = try #require(item["id"] as? String)
            let microphone = try Self.samples(of: URL(fileURLWithPath: try #require(item["microphone"] as? String)))
            let system = try (item["system"] as? String).map { try Self.samples(of: URL(fileURLWithPath: $0)) } ?? []
            let count = max(microphone.count, system.count)
            let soundStart = start.addingTimeInterval(Double(index) * 100_000)
            // Each track as a sound of its own, both from the recording's start.
            var sounds: [(SoundRecord, SoundFileWriter, [Float])] = []
            for (track, samples) in [(SoundTrack.system, system), (.microphone, microphone)] where !samples.isEmpty {
                let sound = try await library.beginSound(track, at: soundStart)
                sounds.append((sound, try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath)), samples))
            }
            let clock = ContinuousClock.now
            for second in stride(from: 0, to: count, by: rate) {
                for (_, writer, samples) in sounds {
                    try await writer.append(Array(samples[min(second, samples.count)..<min(second + rate, samples.count)]) + [Float](
                        repeating: 0, count: max(0, min(second + rate, count) - max(second, samples.count))
                    ))
                }
                if (second / rate + 1) % (SoundFileWriter.fragmentLength / rate) == 0 {
                    for (sound, _, _) in sounds { indexer.readRecordedSound(sound.id) }
                    await indexer.drain()
                }
            }
            var whileOpen: [String: Double] = [:]
            for (sound, _, _) in sounds {
                whileOpen[sound.track.kind] = Double(try await library.transcribedEnd(ofSound: sound.id)) / Double(rate)
            }
            let duration = Double(count) / Double(rate)
            for (sound, writer, _) in sounds {
                try await library.endSound(id: sound.id, at: soundStart.addingTimeInterval(duration), byteCount: await writer.finish())
                indexer.readRecordedSound(sound.id)
            }
            await indexer.drain()
            let taken = ContinuousClock.now - clock
            #expect(try await library.soundsAwaitingText(limit: .max).allSatisfy { waiting in !sounds.contains { $0.0.id == waiting.id } })
            let moment = try await library.moment(at: soundStart.addingTimeInterval(duration / 2), reach: duration)
            let sentences = moment.speech.map { speech -> [String: Any] in
                let value = try? JSONDecoder().decode(SpeechValue.self, from: Data(speech.span.value.utf8))
                return [
                    "track": speech.track?.kind ?? "", "text": speech.text.passages.map(\.text).joined(separator: " "),
                    "start": speech.span.startDate.timeIntervalSince(soundStart),
                    "end": (speech.span.endDate ?? speech.span.startDate).timeIntervalSince(soundStart),
                    "echoCanceller": value?.echoCanceller ?? "",
                ]
            }
            let result: [String: Any] = [
                "id": id, "seconds": duration, "sentences": sentences,
                "whileOpen": whileOpen,
                "taken": Double(taken.components.seconds) + Double(taken.components.attoseconds) / 1e18,
            ]
            // Each result is written as it comes, so that a long run can be read while it goes.
            try results.write(contentsOf: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) + Data("\n".utf8))
        }
    }

    /// The samples of a mono WAV file at the rate the recorder stores. A read can give fewer
    /// frames than asked, so it is read until its end.
    private static func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        #expect(file.processingFormat.sampleRate == Double(SoundTrack.sampleRate))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1 << 16))
        var samples: [Float] = []
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            samples += UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        }
        #expect(Int64(samples.count) == file.length)
        return samples
    }
}
