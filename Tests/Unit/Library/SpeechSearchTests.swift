import Foundation
import Testing
@testable import App

/// Speech has a time of its own even when the screen has not changed.
@Suite(.temporaryFolder) struct SpeechSearchTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func recording(
        frames: [TimeInterval] = [0, 18, 70], windowEnd: TimeInterval? = 1000, withWindowReference: Bool = true
    ) async throws -> (Library, Int64) {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current))
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        if let windowEnd {
            try await library.insert(frontWindow(
                id: 1, bundleID: "call", appName: "Call", windowTitle: "Discussion", url: "https://example.com/meeting", displayID: 1,
                startDate: start, endDate: date(windowEnd)
            ))
        }
        for (i, time) in frames.enumerated() {
            try await library.insert(FrameRecord(
                id: Int64(i + 1), date: date(time), chunkID: 1, chunkIndex: i,
                windowSpanID: windowEnd != nil && withWindowReference ? 1 : nil
            ))
        }
        try await library.sealChunk(id: 1, frameCount: frames.count, byteCount: 1)
        return (library, device)
    }

    private func isFoundWithNoPicture(_ words: String, at seconds: TimeInterval, in library: Library) async throws -> Bool {
        let results = try await library.search(SearchQuery(text: words))
        return results.count == 1 && results[0].frame == nil && results[0].date == date(seconds)
    }

    private func say(
        _ words: String, from first: TimeInterval, to last: TimeInterval, in library: Library, on device: Int64, track: SoundTrack = .system
    ) async throws {
        let sound = try await library.beginSound(track, at: date(first))
        try await library.endSound(id: sound.id, at: date(last), byteCount: 1)
        try await library.storeTestSpeech(
            [HeardSpeech(startDate: date(first), endDate: date(last), text: words)],
            forSound: sound.id, deviceID: device
        )
    }

    @Test(.timeLimit(.minutes(1))) func searchOpensTheLineAtItsStartWithThePictureShowingThen() async throws {
        let (library, device) = try await recording()
        try await say("The ferry tickets", from: 12.25, to: 21, in: library, on: device)
        let result = try #require(try await library.search(SearchQuery(text: "ferry")).first)
        #expect(result.date == date(12.25))
        #expect(result.frame?.date == start)
        #expect(result.reasons == [.speech])
        #expect(try await library.search(SearchQuery(text: "ferry", bundleIDs: ["call"])).isEmpty)
        #expect(try await library.search(SearchQuery(text: "ferry", hosts: ["example.com"])).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func theAppThatPlayedTheSentenceDeterminesItsScope() async throws {
        let (library, device) = try await recording()
        try await say("The ferry", from: 10, to: 14, in: library, on: device, track: .application("player"))
        try await say("The ferry", from: 19, to: 23, in: library, on: device, track: .application("other"))
        try await say("The ferry", from: 30, to: 34, in: library, on: device, track: .microphone)
        let player = SearchQuery(text: "ferry", bundleIDs: ["player"])
        let result = try #require(try await library.search(player).first)
        #expect(result.date == date(10))
        #expect(result.frame?.date == start)
        #expect(result.frame?.bundleID == "call")
        #expect(result.playbackBundleID == "player")
        let microphone = try #require(try await library.search(SearchQuery(text: "ferry")).first)
        #expect(microphone.date == date(30))
        #expect(microphone.playbackBundleID == nil)
        #expect(try await library.search(SearchQuery(text: "ferry", bundleIDs: ["call"])).isEmpty)
        var query = SearchQuery(text: "ferry")
        query.period = DateInterval(start: date(11), end: date(24))
        #expect(try await library.search(query, hiding: ["OTHER"]).map(\.date) == [date(11)])
        query.bundleIDs = ["other"]
        #expect(try await library.search(query, hiding: ["OTHER"]).isEmpty)
        query.period = DateInterval(start: date(21), end: date(22))
        #expect(try await library.search(query, hiding: ["OTHER"]).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aSiteDoesNotIdentifyWhichBrowserTabPlayedTheSentence() async throws {
        let (library, device) = try await recording()
        try await say("The ferry", from: 10, to: 14, in: library, on: device, track: .application("call"))
        try await say("The ferry", from: 19, to: 23, in: library, on: device, track: .application("player"))
        var query = SearchQuery(text: "ferry", hosts: ["example.com"])
        #expect(try await library.search(query).isEmpty)
        query.period = DateInterval(start: date(11), end: date(24))
        query.bundleIDs = ["call"]
        #expect(try await library.search(query, hiding: ["other"]).isEmpty)
        query.hosts = []
        #expect(try await library.search(query, hiding: ["other"]).map(\.date) == [date(11)])
    }

    @Test(.timeLimit(.minutes(1))) func repeatedSpeechUsesTheLatestOccurrenceInsideThePeriod() async throws {
        let (library, device) = try await recording()
        // Transcription can finish in a different order from recording.
        try await say("The elevator", from: 55, to: 63, in: library, on: device)
        try await say("The elevator", from: 11, to: 20, in: library, on: device)
        func found(_ from: TimeInterval, _ to: TimeInterval) async throws -> [SearchResult] {
            try await library.search(SearchQuery(text: "elevator", period: DateInterval(start: date(from), end: date(to))))
        }
        #expect(try await found(0, 100).map(\.date) == [date(55)])
        #expect(try await found(10, 12).map(\.date) == [date(11)])
        let clipped = try #require(try await found(14, 17).first)
        #expect(clipped.date == date(14))
        #expect(clipped.frame?.date == start)
        #expect(try await found(19, 22).map(\.frame?.date) == [date(18)])
        #expect(try await found(20, 55).isEmpty)
        #expect(try await found(21, 54).isEmpty)
        #expect(try await found(64, 80).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func separateSentencesOverOnePictureCanBeRankedAndGroupedByTime() async throws {
        let (library, device) = try await recording(frames: [0])
        try await say("Harbor lights", from: 10, to: 14, in: library, on: device)
        try await say("Harbor traffic", from: 30, to: 34, in: library, on: device)
        try await say("Harbor map", from: 400, to: 404, in: library, on: device)
        let found = try await library.search(SearchQuery(text: "harbor"))
        #expect(found.count == 2)
        let all = found + found.flatMap(\.others)
        #expect(all.map(\.date).sorted() == [date(10), date(30), date(400)])
        #expect(Set(all.map(\.id)).count == 3)
        #expect(Set(all.compactMap(\.frame?.id)) == [1])

        let line = try #require(all.first)
        let frame = try #require(line.frame)
        guard case .speech(let id) = line.id else {
            Issue.record("The result lost its sentence.")
            return
        }
        let spoken = SearchMoment(place: .frame(frame), date: line.date, source: .transcription, speechID: id)
        let picture = SearchMoment(place: .frame(frame), date: frame.date, isFoundByPicture: true)
        let fused = Library.fusing(text: [(moment: spoken, votes: 1)], pictures: [picture])
        #expect(fused.map(\.moment.id) == [line.id, .frame(1)])
        #expect(fused.first?.votes == 1)
        #expect(Library.following([spoken], with: [picture]).map(\.id) == [.frame(1)])

        // The same on-screen word also marks both pictures, even minutes apart.
        let text = FrameContent(lines: [
            .init(text: "Harbor", box: CGRect(x: 0, y: 0, width: 0.5, height: 0.1), isInFrontWindow: true)
        ])
        try await library.setReading(text.reading, forFrame: frame.id)
        let marked = try await library.search(SearchQuery(text: "harbor"))
        #expect(marked.count == 2)
        let every = marked + marked.flatMap(\.others)
        #expect(every.count == 4)
        #expect(every.allSatisfy { !$0.matches.isEmpty })
    }

    @Test(.timeLimit(.minutes(1))) func aPictureWithoutWindowMetadataCanStillShowSpeech() async throws {
        let (library, device) = try await recording(frames: [0], withWindowReference: false)
        try await say("Breakfast", from: 12, to: 22, in: library, on: device)
        let result = try #require(try await library.search(SearchQuery(text: "breakfast")).first)
        #expect(result.date == date(12))
        #expect(result.frame?.date == start)
    }

    @Test(.timeLimit(.minutes(1))) func whatWasSaidBeforeTheTimelineStartsHasNoPicture() async throws {
        let (library, device) = try await recording(frames: [0], windowEnd: nil)
        try await say("Breakfast", from: 12, to: 22, in: library, on: device)
        #expect(try await isFoundWithNoPicture("breakfast", at: 12, in: library))
    }

    @Test(.timeLimit(.minutes(1))) func aFrontWindowOnAnotherDeviceDoesNotStealThePicture() async throws {
        let (library, device) = try await recording()
        let other = try await library.deviceID(identifier: "another", model: "Test")
        let window = WindowValue(
            bundleID: "other", applicationName: "Other", title: nil, url: nil, displayID: 2, frame: nil, isFront: true
        )
        try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: other, startDate: date(10), endDate: date(40),
            resolution: 0, identifier: nil, value: StateReading.encoded(window), source: "test"
        ))
        try await say("Breakfast", from: 12, to: 22, in: library, on: device)
        let result = try #require(try await library.search(SearchQuery(text: "breakfast")).first)
        #expect(result.frame?.bundleID == "call")
        #expect(result.date == date(12))
    }

    @Test(.timeLimit(.minutes(1))) func whatWasSaidWithNoWindowInFrontForALongTimeHasNoPicture() async throws {
        let (library, device) = try await recording(frames: [0], windowEnd: 8)
        try await say("Morning", from: 12, to: 16, in: library, on: device)
        #expect(try await isFoundWithNoPicture("morning", at: 12, in: library))
    }

    @Test(.timeLimit(.minutes(1))) func aShortPauseKeepsTheLastPicture() async throws {
        let (library, device) = try await recording()
        try await say("Breakfast", from: 12, to: 16, in: library, on: device)
        try await library.insert(SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: device, startDate: date(10), endDate: date(17), resolution: 0,
            identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
        ))
        let result = try #require(try await library.search(SearchQuery(text: "breakfast")).first)
        #expect(result.date == date(12))
        #expect(result.frame?.date == start)
    }

    @Test(.timeLimit(.minutes(1))) func aSentenceNeverBorrowsAFuturePictureOrAnotherDevicesPicture() async throws {
        let (library, device) = try await recording(frames: [18])
        try await say("Breakfast", from: 12, to: 22, in: library, on: device)
        #expect(try await isFoundWithNoPicture("breakfast", at: 12, in: library))
        let other = try await library.deviceID(identifier: "another", model: "Test")
        try await say("Supper", from: 30, to: 35, in: library, on: other)
        #expect(try await isFoundWithNoPicture("supper", at: 30, in: library))
    }

    @Test(.timeLimit(.minutes(1))) func twoPausesThatTouchLeaveWhatWasSaidWithNoPicture() async throws {
        let (library, device) = try await recording(frames: [0])
        try await say("River", from: 320, to: 330, in: library, on: device)
        for start in [20.0, 320.0] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.unavailableKind, deviceID: device, startDate: date(start), endDate: date(start + 300), resolution: 0,
                identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
            ))
        }
        #expect(try await isFoundWithNoPicture("river", at: 320, in: library))
    }

    @Test(.timeLimit(.minutes(1))) func overlappingWindowsKeepTheLaterEnd() async throws {
        let (library, device) = try await recording(frames: [0])
        try await library.insert(frontWindow(
            id: 2, bundleID: "call", appName: "Call", windowTitle: "Discussion", url: nil, displayID: 1,
            startDate: date(10), endDate: date(20)
        ))
        try await say("River", from: 400, to: 410, in: library, on: device)
        #expect(try await library.search(SearchQuery(text: "river")).map(\.date) == [date(400)])
    }

    @Test(.timeLimit(.minutes(1))) func aPauseThatMakesAGapOnTheTimelineLeavesSpeechWithNoPicture() async throws {
        let (library, device) = try await recording()
        let other = try await library.deviceID(identifier: "another", model: "Test")
        try await say("Rolling hills", from: 400, to: 404, in: library, on: device)
        func pause(_ id: Int64) async throws {
            try await library.insert(SpanRecord(
                kind: SpanRecord.unavailableKind, deviceID: id, startDate: date(100), endDate: date(800), resolution: 0,
                identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
            ))
        }
        #expect(try await library.search(SearchQuery(text: "hills")).map(\.date) == [date(400)])
        try await pause(other)
        #expect(try await library.recordedFrames(at: [date(400)]).isEmpty)
        #expect(try await isFoundWithNoPicture("hills", at: 400, in: library))
        try await pause(device)
        #expect(try await isFoundWithNoPicture("hills", at: 400, in: library))
        try await say("Rolling hills", from: 12, to: 16, in: library, on: device)
        #expect(try await library.search(SearchQuery(text: "hills")).map(\.date) == [date(12)])
    }
}
