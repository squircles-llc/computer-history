import Foundation
import Synchronization
import Testing
@testable import App

/// What a request to delete a stretch of time takes, and that nothing outside it changes.
/// The limit only ends a test that stands still: one of them takes 17 s alone, and more than
/// a minute among all the others, which take about five minutes together.
@Suite(.temporaryFolder, .timeLimit(.minutes(10))) struct StretchDeletionTests {
    private func delete(_ world: RetentionWorld, from start: TimeInterval, to end: TimeInterval) async throws -> RecordingsDeletion {
        let id = try #require(try await world.library.requestDeletion(from: world.at(start), to: world.at(end)))
        return try #require(try await world.library.runDeletions()[id])
    }

    private func spans(_ world: RetentionWorld, _ kind: String) async throws -> [SpanRecord] {
        try await world.library.spans(from: .distantPast, to: .distantFuture, kinds: [kind]).sorted { $0.startDate < $1.startDate }
    }

    /// The bounds of spans in seconds from the world's date, with infinity for one still open.
    private func bounds(_ world: RetentionWorld, _ kind: String) async throws -> [[TimeInterval]] {
        try await spans(world, kind).map { [$0.startDate.timeIntervalSince(world.at(0)), $0.endDate?.timeIntervalSince(world.at(0)) ?? .infinity] }
    }

    private func requestCount(_ world: RetentionWorld) throws -> [Int64] {
        try world.raw.query("SELECT COUNT(*) FROM deletion") { $0.integer(0) }
    }

    /// One movie holds pictures before, at the start of, in, at the end of and after the
    /// stretch. It is written again without those from the start up to the end, and the words
    /// that only they showed are gone from the database and from search.
    @Test func onlyThePicturesOfTheStretchGo() async throws {
        let world = try await RetentionWorld()
        let window = try await world.recordWindow(titled: "Notes", from: 0, to: 50)
        let movie = try await world.recordMovie(id: 1, [
            .init(id: 1, seconds: 5, gray: 20, window: window, text: "aardvark"),
            .init(id: 2, seconds: 10, gray: 70, window: window, text: "zyzzyva"),
            .init(id: 3, seconds: 15, gray: 120, window: window, text: "quokka"),
            .init(id: 4, seconds: 20, gray: 170, window: window, text: "narwhal"),
            .init(id: 5, seconds: 25, gray: 220, window: window, text: "pangolin"),
        ])
        let deletion = try await delete(world, from: 10, to: 20)
        try deletion.requireComplete()
        #expect(deletion.deleted.frames == 2)
        for id in [Int64(2), 3] { #expect(try await world.library.frame(id: id) == nil) }
        for (id, gray) in [(Int64(1), 20), (4, 170), (5, 220)] {
            #expect(abs(try #require(try await world.gray(ofFrame: id)) - gray) < 25, "\(id)")
        }
        #expect(!world.fileExists(movie))
        for word in ["zyzzyva", "quokka"] {
            #expect(try await world.found(word).isEmpty)
            #expect(!world.databaseHolds(word))
        }
        for word in ["aardvark", "narwhal", "pangolin"] { #expect(try await world.found(word).count == 1) }
        #expect(try requestCount(world) == [0])
        try await world.library.close()
    }

    /// A window that was in front before, in and after the stretch becomes two. The later one
    /// keeps the number that the recorder knows it by, and each has the pictures of its time.
    @Test(arguments: [50, nil] as [TimeInterval?]) func aWindowAcrossTheStretchBecomesTwo(end: TimeInterval?) async throws {
        let world = try await RetentionWorld()
        let window = try await world.recordWindow(titled: "Notes", from: 0, to: end)
        try await world.recordMovie(id: 1, [
            .init(id: 1, seconds: 5, gray: 20, window: window), .init(id: 2, seconds: 15, gray: 120, window: window),
            .init(id: 3, seconds: 25, gray: 220, window: window),
        ])
        try await delete(world, from: 10, to: 20).requireComplete()
        #expect(try await bounds(world, SpanRecord.windowKind) == [[0, 10], [20, end ?? .infinity]])
        let windows = try await spans(world, SpanRecord.windowKind)
        #expect(windows.map(\.id).last == window)
        #expect(windows.first?.uuid != windows.last?.uuid)
        #expect(windows.allSatisfy { $0.value == windows[0].value })
        let shown = try world.raw.query("SELECT windowSpanID FROM frame ORDER BY id") { $0.integer(0) }
        #expect(shown == windows.map(\.id))
        try await world.library.close()
    }

    /// The sound being recorded is closed first only when the stretch can hold some of it: when
    /// a file that is still written began before its end, or what was heard then may still wait
    /// for its file.
    @Test func onlyAStretchWithLiveSoundClosesTheRecording() {
        func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
        func closes(_ requests: [Library.DeletionRequest], settled: Date, begun: [Date]) -> Bool {
            AppServices.holdsLiveSound(requests, settledBefore: settled, filesBegunAt: begun)
        }
        let stretch = Library.DeletionRequest(id: 1, apps: nil, start: date(0), moment: date(100), rowsGone: false)
        #expect(!closes([stretch], settled: date(120), begun: [date(110)]))
        #expect(!closes([stretch], settled: .distantFuture, begun: []))
        #expect(closes([stretch], settled: date(120), begun: [date(90)]))
        // However long ago the stretch ended, its samples still wait.
        #expect(closes([stretch], settled: date(80), begun: []))
        let apps = Library.DeletionRequest(id: 2, apps: "[]", start: nil, moment: date(50), rowsGone: false)
        #expect(closes([stretch, apps], settled: .distantFuture, begun: []))
    }

    /// States that end or begin in the stretch keep the part outside it, those in it go, and
    /// those that only meet it stay as they are.
    @Test func statesKeepTheirPartsOutside() async throws {
        let world = try await RetentionWorld()
        for (start, end) in [(0.0, 10.0), (1, 15), (11, 12), (14, 30), (20, 40)] {
            _ = try await world.recordState("test", from: start, to: end)
        }
        let deletion = try await delete(world, from: 10, to: 20)
        try deletion.requireComplete()
        #expect(deletion.deleted.spans == 1)
        #expect(try await bounds(world, "test") == [[0, 10], [1, 10], [20, 30], [20, 40]])
        try await world.library.close()
    }

    /// The start of a use of the microphone is as uncertain as before, so the speech beside it
    /// stays as hidden from agents as it was.
    @Test func aCutStateKeepsItsUncertainty() async throws {
        let world = try await RetentionWorld()
        for end in [15.0, 30] {
            try await world.library.insert(SpanRecord(
                kind: AudioStateSource.inputUseKind, deviceID: world.device, startDate: world.at(5), endDate: world.at(end), resolution: 3,
                identifier: "\(end)", value: "{}", source: "test"
            ))
        }
        try await delete(world, from: 10, to: 20).requireComplete()
        #expect(try await bounds(world, AudioStateSource.inputUseKind) == [[5, 10], [5, 10], [20, 30]])
        #expect(try await spans(world, AudioStateSource.inputUseKind).allSatisfy { $0.resolution == 3 })
        try await world.library.close()
    }

    /// The icon of a site that was visited in the stretch alone goes, as it tells of the visit.
    @Test func theIconOfASiteOfTheStretchGoes() async throws {
        let world = try await RetentionWorld()
        for (host, start, end) in [("within.example", 12.0, 15.0), ("across.example", 0, 14), ("across.example", 16, 18)] {
            let value = WindowValue(
                bundleID: "com.example.browser", applicationName: "Browser", title: host, url: "https://\(host)/page", document: nil, displayID: 1,
                frame: nil, isFront: true
            )
            try await world.library.insert(SpanRecord(
                kind: SpanRecord.windowKind, deviceID: world.device, startDate: world.at(start), endDate: world.at(end), resolution: 0, identifier: nil,
                value: StateReading.encoded(value), source: "test"
            ))
            #expect(try await world.library.save(SiteRecord(host: host, icon: Data([1]), checkedDate: world.at(start))))
        }
        try await delete(world, from: 10, to: 20).requireComplete()
        #expect(try await world.library.site(host: "within.example") == nil)
        #expect(try await world.library.site(host: "across.example") != nil)
        try await world.library.close()
    }

    /// What another device reported of a time in the stretch is known by that report alone and
    /// goes whole. What it reported from before the stretch is kept on both sides.
    @Test func aReportFromTheStretchGoesWhole() async throws {
        let world = try await RetentionWorld()
        for (start, end) in [(5.0, 30.0), (12, 35)] {
            try await world.library.insert(SpanRecord(
                kind: SpanRecord.focusKind, deviceID: world.device, startDate: world.at(start), endDate: world.at(end), resolution: 0,
                identifier: "\(start)", value: "{}", source: BiomeStream.focusMode.source
            ))
        }
        try await delete(world, from: 10, to: 20).requireComplete()
        #expect(try await bounds(world, SpanRecord.focusKind) == [[5, 10], [20, 30]])
        try await world.library.close()
    }

    /// Typing has one time for its whole text, so a run that meets the stretch goes whole. One
    /// that ended at its start, or began at its end, stays.
    @Test func typingThatMeetsTheStretchGoesWhole() async throws {
        let world = try await RetentionWorld()
        try await world.recordTyping("before", at: 5, for: 5)
        try await world.recordTyping("into", at: 9, for: 2)
        try await world.recordTyping("across", at: 8, for: 20)
        try await world.recordTyping("inside", at: 12, for: 1)
        try await world.recordTyping("out", at: 19, for: 5)
        try await world.recordTyping("after", at: 20, for: 1)
        try await delete(world, from: 10, to: 20).requireComplete()
        let typed = try await world.typedTexts()
        #expect(typed.count == 2 && typed[0].contains("before") && typed[1].contains("after"), "\(typed)")
        try await world.library.close()
    }

    /// A sound across the stretch is cut in two, one in it goes, and those outside are the
    /// same files as before.
    @Test func onlyTheSoundOfTheStretchGoes() async throws {
        let world = try await RetentionWorld()
        let across = try await world.recordSound(.system, from: 0, for: 40)
        let inside = try await world.recordSound(.microphone, from: 12, for: 5)
        let before = try await world.recordSound(.microphone, from: 0, for: 10)
        let after = try await world.recordSound(.microphone, from: 20, for: 10)
        try await world.recordSpeech("zyzzyva", from: 13, to: 14, in: inside)
        try await world.recordSpeech("aardvark", from: 3, to: 4, in: before)
        try await world.recordSpeech("pangolin", from: 23, to: 24, in: after)
        try await delete(world, from: 10, to: 20).requireComplete()

        let sounds = try await world.library.sounds(from: .distantPast, to: .distantFuture)
        #expect(sounds.filter { $0.track == .microphone }.map(\.id).sorted() == [before.id, after.id].sorted())
        for sound in [inside, across] { #expect(!world.fileExists(world.location.soundURL(relativePath: sound.relativePath))) }
        let parts = sounds.filter { $0.track == .system }.sorted { $0.startDate < $1.startDate }
        try #require(parts.count == 2)
        #expect(parts[0].startDate == world.at(0))
        let gap = (from: try #require(parts[0].endDate).timeIntervalSince(world.at(10)), to: parts[1].startDate.timeIntervalSince(world.at(20)))
        #expect(gap.from <= 0 && gap.from > -0.2 && gap.to <= 0 && gap.to > -0.2, "\(gap)")
        #expect(abs(try #require(parts[1].endDate).timeIntervalSince(world.at(40))) < 0.01)
        for part in parts { #expect(world.fileExists(world.location.soundURL(relativePath: part.relativePath))) }
        #expect(try await world.found("zyzzyva").isEmpty)
        #expect(!world.databaseHolds("zyzzyva"))
        #expect(try await spans(world, SpanRecord.speechKind).map(\.startDate) == [world.at(3), world.at(23)])

        // The same stretch again finds nothing more to take.
        let again = try await delete(world, from: 10, to: 20)
        try again.requireComplete()
        #expect(again.deleted.sounds == 0)
        try await world.library.close()
    }

    /// While a sound of the stretch is still being recorded it stays, with the uses that say
    /// whose it is. The request is told as not done, and Try Again finishes it.
    @Test func aSoundStillBeingRecordedKeepsTheRequest() async throws {
        let world = try await RetentionWorld()
        let sound = try await world.library.beginSound(.microphone, at: world.at(0))
        let writer = try await SoundFileWriter(url: world.location.soundURL(relativePath: sound.relativePath))
        for _ in 0..<40 { try await writer.append([Float](repeating: 0.25, count: SoundTrack.sampleRate)) }
        _ = try await world.recordState(AudioStateSource.inputUseKind, from: 12, to: 15)
        _ = try await world.recordState("test", from: 12, to: 15)
        #expect(try await delete(world, from: 10, to: 20).problems.contains(.soundBeingRecorded))
        #expect(try await bounds(world, AudioStateSource.inputUseKind) == [[12, 15]])
        #expect(try await bounds(world, "test").isEmpty)
        #expect(try requestCount(world) == [1])

        try await world.library.endSound(id: sound.id, at: world.at(40), byteCount: try await writer.finish())
        try await world.library.retryDeletions()
        for deletion in try await world.library.runDeletions().values { try deletion.requireComplete() }
        #expect(try await bounds(world, AudioStateSource.inputUseKind).isEmpty)
        #expect(try await world.library.sounds(from: .distantPast, to: .distantFuture).count == 2)
        #expect(try requestCount(world) == [0])
        try await world.library.close()
    }

    /// The stretch is a break on the timeline: no picture from before it stands for a time in
    /// it, and the log says why nothing is there.
    @Test func thePictureBeforeDoesNotStandForTheStretch() async throws {
        let world = try await RetentionWorld()
        let window = try await world.recordWindow(titled: "Notes", from: 0, to: 600)
        try await world.recordMovie(id: 1, [
            .init(id: 1, seconds: 50, gray: 20, window: window), .init(id: 2, seconds: 150, gray: 120, window: window),
            .init(id: 3, seconds: 550, gray: 220, window: window),
        ])
        try await delete(world, from: 100, to: 500).requireComplete()
        #expect(try await world.library.moment(at: world.at(90)).frame?.reference.id == 1)
        for seconds in [100.0, 300, 499, 500, 540] {
            #expect(try await world.library.moment(at: world.at(seconds)).frame == nil, "\(seconds)")
        }
        #expect(try await world.library.moment(at: world.at(560)).frame?.reference.id == 3)
        let said = try await spans(world, SpanRecord.unavailableKind)
        #expect(said.count == 1 && said[0].identifier == ActivityRecorder.logIdentifier && ActivityController.isUnrecorded(said[0]))
        #expect(try await bounds(world, SpanRecord.unavailableKind) == [[100, 500]])
        let layout = try await TimelineLayout.load(from: world.library, since: world.at(0), through: world.at(600), extending: nil)
        #expect(layout.screenGaps.contains { abs(layout.clockDate(at: $0.lowerBound).timeIntervalSince(world.at(100))) < 0.01
                && abs(layout.clockDate(at: $0.upperBound).timeIntervalSince(world.at(500))) < 0.01 })
        #expect(await MomentDescription.notRecordedLine(for: layout.unrecorded(at: world.at(300), pictureAt: nil))?.text == "Recordings deleted")
        #expect(layout.unrecorded(at: world.at(50), pictureAt: nil).isEmpty)
        try await world.library.close()
    }

    /// A stretch cannot reach past now, and one that then holds next to nothing is no request.
    @Test func aStretchEndsNowAtTheLatest() async throws {
        let world = try await RetentionWorld()
        #expect(try await world.library.requestDeletion(from: world.at(20), to: world.at(10)) == nil)
        #expect(try await world.library.requestDeletion(from: world.at(20), to: world.at(40), now: world.at(20)) == nil)
        let id = try #require(try await world.library.requestDeletion(from: world.at(20), to: world.at(40), now: world.at(30)))
        let request = try #require(try await world.library.pendingDeletions().first)
        #expect(request.id == id && request.start == world.at(20) && request.moment == world.at(30) && !request.clears)
        try await world.library.close()
    }

    /// The activity log could not be saved, so it may still write what it holds of the stretch:
    /// nothing of the stretch goes yet.
    @Test func theStretchWaitsForTheActivityLog() async throws {
        let world = try await RetentionWorld()
        _ = try await world.recordState("test", from: 12, to: 15)
        let id = try #require(try await world.library.requestDeletion(from: world.at(10), to: world.at(20)))
        let pass = await world.library.runDeletions(try await world.library.pendingDeletions(), before: nil, mayDeleteRecordsOfApps: false)
        #expect(pass.requests[id]?.problems == [.recordsNotDeleted])
        #expect(try await bounds(world, "test") == [[12, 15]])
        #expect(try requestCount(world) == [1])
        try await world.library.close()
    }

    /// The app stops after any step. The library as it was then is opened again, and the next
    /// pass finishes the request with the same result.
    @Test func aDeletionCutOffAfterAnyStepFinishes() async throws {
        let world = try await RetentionWorld()
        let window = try await world.recordWindow(titled: "Notes", from: 0, to: 50)
        try await world.recordMovie(id: 1, [
            .init(id: 1, seconds: 5, gray: 20, window: window, text: "aardvark"), .init(id: 2, seconds: 15, gray: 120, window: window, text: "zyzzyva"),
            .init(id: 3, seconds: 25, gray: 220, window: window, text: "pangolin"),
        ])
        _ = try await world.recordSound(.system, from: 0, for: 40)
        try await world.recordTyping("inside", at: 12, for: 1)
        try await world.library.commit()
        let taken = Mutex<[(step: Library.DeletionStep?, copy: LibraryLocation)]>([])
        let directory = world.location.directory
        @Sendable func take(_ step: Library.DeletionStep?) {
            let copy = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Stretch-\(UUID().uuidString)"))
            do { try FileManager.default.copyItem(at: directory, to: copy.directory) } catch { Issue.record(error) }
            taken.withLock { $0.append((step, copy)) }
        }
        await world.library.endDeletions { step in
            take(step)
            return false
        }
        let id = try #require(try await world.library.requestDeletion(from: world.at(10), to: world.at(20)))
        try await world.library.commit()
        take(nil)
        try #require(try await world.library.runDeletions()[id]).requireComplete()
        try await world.library.close()
        #expect(Set(taken.withLock { $0.compactMap(\.step) }).isSuperset(of: [.chunk, .soundWritten, .sound, .page, .files, .index, .log, .note]))
        for (step, copy) in taken.withLock({ $0 }) {
            let name = step.map { "\($0)" } ?? "stored"
            let reopened = try await RetentionWorld(reopening: copy)
            for result in try await reopened.library.runDeletions().values { try result.requireComplete() }
            #expect(try requestCount(reopened) == [0], "\(name)")
            #expect(try reopened.raw.query("SELECT id FROM frame ORDER BY id") { $0.integer(0) } == [1, 3], "\(name)")
            #expect(try await bounds(reopened, SpanRecord.windowKind) == [[0, 10], [20, 50]], "\(name)")
            #expect(try await bounds(reopened, SpanRecord.unavailableKind) == [[10, 20]], "\(name)")
            #expect(try await reopened.library.sounds(from: .distantPast, to: .distantFuture).count == 2, "\(name)")
            #expect(try await reopened.typedTexts().isEmpty, "\(name)")
            #expect(try await reopened.library.deletedPeriods() == [DateInterval(start: world.at(10), end: world.at(20))], "\(name)")
            #expect(!reopened.databaseHolds("zyzzyva"), "\(name)")
            try await reopened.library.close()
        }
    }
}
