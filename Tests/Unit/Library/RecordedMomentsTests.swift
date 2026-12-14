import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder)
struct RecordedMomentsTests {
    private func library() throws -> Library {
        try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Recordings-\(UUID().uuidString)")))
    }

    private func date(_ seconds: Double) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000 + seconds)
    }

    private func span(_ kind: String, _ start: Double, _ end: Double?, device: Int64 = 1) -> SpanRecord {
        SpanRecord(
            kind: kind, deviceID: device, startDate: date(start), endDate: end.map(date), resolution: 0,
            identifier: nil, value: "{}", source: "test"
        )
    }

    @Test(.timeLimit(.minutes(1))) func overlapsAndPointsStayExactAcrossDevices() async throws {
        let library = try library()
        let device = try await library.deviceID(syncIdentifier: "second", platform: "iPhone", systemBuild: nil)
        try await library.insert(span(SpanRecord.unavailableKind, 0, 999))
        try await library.insert(span(SessionStateSource.asleepKind, 0, 999))
        try await library.insert(span(SpanRecord.exclusionKind, 0, nil))
        try await library.insert(span(InputIdleSource.kind, 0, nil))
        #expect(try await library.firstRecordedDate(onOrAfter: date(0)) == nil)
        #expect(try await library.lastRecordedDate(before: date(900)) == nil)

        try await library.insert(span(SpanRecord.interactionKind, 10, 30, device: device))
        try await library.insert(span(SelectionStateSource.kind, 15, 17))
        try await library.insert(span(SpanRecord.appFocusKind, 20, 42, device: device))
        try await library.insert(span(AudioStateSource.outputUseKind, 42, 50))
        try await library.insert(span(SpanRecord.focusKind, 60, nil, device: device))
        try await library.insert(span(AudioStateSource.deviceKind, 65, nil))
        try await library.insert(EventRecord(kind: "interaction", deviceID: device, date: date(50), value: "{}", source: "test"))
        try await library.insert(EventRecord(kind: "keyPress", deviceID: 1, date: date(12), value: "{}", source: "test"))
        try await library.addMarker(at: date(50))
        try await library.addMarker(at: date(51.25))
        let all = try await library.recordedMoments(in: [date(0)...date(999)])
        #expect(all.frames.isEmpty)
        #expect(all.recorded == [
            date(10)...date(50), date(50)...date(50), date(51.25)...date(51.25), date(60)...date(60), date(65)...date(65),
        ])
        #expect(try await library.firstRecordedDate(onOrAfter: date(0)) == date(10))
        #expect(try await library.firstRecordedDate(onOrAfter: date(21)) == date(21))
        #expect(try await library.firstRecordedDate(onOrAfter: date(52)) == date(60))
        #expect(try await library.firstRecordedDate(onOrAfter: date(66)) == nil)
        #expect(try await library.lastRecordedDate(before: date(45)) == Library.lastMoment(before: date(45)))
        #expect(try await library.lastRecordedDate(before: date(51.25)) == date(50))
        #expect(try await library.lastRecordedDate(before: date(999)) == date(65))
    }

    @Test(.timeLimit(.minutes(1))) func soundCoversOnlyItsActualTime() async throws {
        let library = try library()
        let reference = try await library.beginSound(.played, at: date(3))
        try await library.endSound(id: reference.id, at: date(900), byteCount: 10)
        #expect(try await library.recordedMoments(in: [date(0)...date(900)]).recorded.isEmpty)
        let sound = try await library.beginSound(.microphone, at: date(10))
        let open = try await library.recordedMoments(in: [date(0)...date(50), date(120)...date(200)])
        #expect(open.recorded == [date(10)...date(50), date(50)...date(50), date(120)...date(200), date(200)...date(200)])
        #expect(try await library.firstRecordedDate(onOrAfter: date(100)) == date(100))
        let revision = await library.timelineRevision
        try await library.endSound(id: sound.id, at: date(150), byteCount: 120)
        #expect(await library.timelineRevision != revision)
        let clipped = try await library.recordedMoments(in: [date(20)...date(150), date(152)...date(220)])
        #expect(clipped.recorded == [date(20)...date(150)])
        #expect(try await library.firstRecordedDate(onOrAfter: date(150)) == nil)
        #expect(try await library.lastRecordedDate(before: date(300)) == Library.lastMoment(before: date(150)))
    }

    @Test(.timeLimit(.minutes(1))) func screenJumpsChooseOnlyAdjacentReadablePictures() async throws {
        let library = try library()
        let target = date(10)
        for (id, time) in [(1, 5.0), (2, 9.875), (3, 10.25), (4, 10.125), (5, 25)] {
            try await library.insert(ChunkRecord(
                id: Int64(id), relativePath: "\(id).mov", displayID: UInt32(id), width: 10, height: 10, startDate: date(time)
            ))
            try await library.insert(FrameRecord(id: Int64(id), date: date(time), chunkID: Int64(id), chunkIndex: 0, windowSpanID: nil))
            if id != 4 { try await library.sealChunk(id: Int64(id), frameCount: 1, byteCount: 10) }
        }
        let near = try await library.screenRecordings(around: target)
        #expect(near.previous == date(9.875))
        #expect(near.next == date(10.25))
        #expect(near.surround(date(10.124)))
        #expect(!near.surround(date(10.25)))
        #expect(try await library.screenRecordings(around: date(5)).previous == nil)
        #expect(try await library.screenRecordings(around: date(25)).next == nil)
        #expect(try await library.screenRecording(at: date(10.25), adjacentTo: target)?.displayID == 3)
        let revision = await library.pictureRevision
        try await library.addMarker(at: target)
        #expect(await library.pictureRevision == revision)
        try await library.sealChunk(id: 4, frameCount: 1, byteCount: 10)
        #expect(await library.pictureRevision != revision)
        #expect(try await library.screenRecording(at: date(10.25), adjacentTo: target) == nil)
        #expect(try await library.screenRecording(at: date(10.125), adjacentTo: target)?.displayID == 4)
    }

    @Test(.timeLimit(.minutes(1))) func aPictureWithoutAWindowCanOnlyShowAtItsOwnTime() async throws {
        let library = try library()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(1)))
        try await library.insert(FrameRecord(id: 1, date: date(10), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        let gap = date(0)...date(500)
        #expect(try await library.recordedMoments(in: [gap]).frames.isEmpty)
        #expect(try await library.firstRecordedDate(onOrAfter: date(0)) == nil)
        #expect(try await library.lastRecordedDate(before: date(500)) == nil)
        #expect(try await library.activeHours(from: date(0), to: date(500)).isEmpty)
        let revision = await library.timelineRevision
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 10)
        #expect(await library.timelineRevision != revision)
        try await library.insert(span(SpanRecord.interactionKind, 200, 300))
        let result = try await library.recordedMoments(in: [gap])
        #expect(result.frames == [Library.TimelineFrame(id: 1, date: date(10), displayID: 1)])
        #expect(result.recorded == [date(10)...date(10), date(200)...date(300)])
        #expect(try await library.recordedFrames(at: [date(10), date(20), date(210)]).mapValues(\.id) == [date(10): 1])
        #expect(try await library.moment(at: date(10)).frame?.reference.id == 1)
        #expect(try await library.moment(at: date(10), showing: nil).frame == nil)
        #expect(try await library.moment(at: date(210)).frame == nil)
    }

    @Test(.timeLimit(.minutes(1))) func inferringAPictureNeverCrossesAShortInterruption() async throws {
        let library = try library()
        try await library.insert(frontWindow(
            id: 1, bundleID: "example", appName: "Example", windowTitle: nil, url: nil, displayID: 1,
            startDate: date(0), endDate: date(60)
        ))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
        try await library.insert(FrameRecord(id: 1, date: date(10), chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(50), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 20)
        try await library.insert(span(SessionStateSource.displaysAsleepKind, 20, 28))
        #expect(try await library.moment(at: date(5)).frame == nil)
        #expect(try await library.moment(at: date(15)).frame?.reference.id == 1)
        #expect(try await library.moment(at: date(25)).frame == nil)
        #expect(try await library.moment(at: date(30)).frame == nil)
        #expect(try await library.moment(at: date(52)).frame?.reference.id == 2)
        #expect(try await library.moment(at: date(62)).frame == nil)
        let held = try #require(try await library.frame(at: date(10)))
        #expect(try await library.moment(at: date(25), showing: held).frame?.reference.id == 1)
    }

    @Test(.timeLimit(.minutes(1))) func readersKeepIndependentRevisions() async throws {
        let library = try library()
        _ = try await library.recordedMoments(in: [date(0)...date(100)])
        let revision = await library.timelineRevision
        try await library.commit()
        #expect(await library.timelineRevision == revision)
        try await library.insert(EventRecord(kind: "clipboardChanged", deviceID: 1, date: date(101), value: "{}", source: "test"))
        #expect(await library.earliestRecordingChange(since: revision) == date(101))
        let laterRevision = await library.timelineRevision
        _ = try await library.recordedMoments(in: [date(0)...date(10)])
        _ = try await library.recordedMoments(in: [])
        try await library.insert(EventRecord(kind: "interaction", deviceID: 1, date: date(60), value: "{}", source: "test"))
        #expect(await library.earliestRecordingChange(since: revision) == date(60))
        #expect(await library.earliestRecordingChange(since: laterRevision) == date(60))
        let current = try await library.recordedMoments(in: [date(0)...date(100)])
        #expect(current.recorded == [date(60)...date(60)])
        for i in 1...300 {
            try await library.insert(EventRecord(kind: "interaction", deviceID: 1, date: date(100 + Double(i)), value: "{}", source: "test"))
        }
        #expect(await library.earliestRecordingChange(since: revision) == .distantPast)
        let newest = await library.timelineRevision
        #expect(await library.earliestRecordingChange(since: newest - 1) == date(400))
        #expect(await library.earliestRecordingChange(since: newest) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func calendarShowsHoursWithSoundAndOtherActivityOnly() async throws {
        let library = try library()
        let start = Date(timeIntervalSince1970: 1_700_006_400)
        let sound = try await library.beginSound(.microphone, at: start - 10)
        try await library.endSound(id: sound.id, at: start + 7200, byteCount: 20)
        try await library.addMarker(at: start + 10800)
        try await library.insert(EventRecord(kind: "interaction", deviceID: 1, date: start + 14430, value: "{}", source: "test"))
        try await library.insert(SpanRecord(
            kind: SpanRecord.interactionKind, deviceID: 1, startDate: start + 21610, endDate: start + 28800,
            resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        let hours = try await library.activeHours(from: start, to: start + 32400, timeZone: .gmt)
        #expect(hours == [start, start + 3600, start + 10800, start + 14400, start + 21600, start + 25200])
    }

    @Test(.timeLimit(.minutes(1))) func recoveryRemovesOnlyTheEmptyOpenSound() async throws {
        let library = try library()
        let empty = try await library.beginSound(.microphone, at: date(0))
        let kept = try await library.beginSound(.microphone, at: date(100))
        #expect(try await library.firstRecordedDate(onOrAfter: date(30)) == date(30))
        let revision = await library.timelineRevision
        try await library.deleteEmptySound(empty)
        #expect(await library.earliestRecordingChange(since: revision) != nil)
        #expect(try await library.firstRecordedDate(onOrAfter: date(30)) == date(100))
        #expect(try await library.recordedMoments(in: [date(50)...date(60)]).recorded.isEmpty)
        try await library.endSound(id: kept.id, at: date(120), byteCount: 10)
        try await library.deleteEmptySound(kept)
        #expect(try await library.recordedMoments(in: [date(0)...date(200)]).recorded == [date(100)...date(120)])
        #expect(try await library.firstRecordedDate(onOrAfter: date(125)) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func consecutivePicturesWithoutWindowsAreAvailableBetweenTheirDates() async throws {
        let library = try library()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 2, width: 10, height: 10, startDate: date(1)))
        try await library.insert(FrameRecord(id: 1, date: date(10), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.insert(FrameRecord(id: 2, date: date(15), chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 20)
        #expect(try await library.recordedFrames(at: [date(5), date(14), date(16)]).mapValues(\.id) == [date(14): 1])
        #expect(try await library.moment(at: date(14)).frame?.reference.id == 1)
        try await library.insert(span(SessionStateSource.displaysAsleepKind, 11, 12))
        #expect(try await library.recordedFrames(at: [date(14)]).isEmpty)
        #expect(try await library.moment(at: date(14)).frame == nil)
    }

    @Test func recordedWindowsAndExactSelectionsCanStandAlone() async throws {
        let library = try library()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: nil, url: nil, displayID: 1,
            startDate: date(5), endDate: date(20)
        ))
        try await library.insert(span(SelectionStateSource.kind, 60, 60))
        try await library.insert(span(SpanRecord.windowKind, 70, 80))
        #expect(try await library.recordedMoments(in: [date(0)...date(90)]).recorded == [
            date(5)...date(20), date(60)...date(60), date(70)...date(80),
        ])
        #expect(try await library.firstRecordedDate(onOrAfter: date(10)) == date(10))
        #expect(try await library.recordedMoments(in: [date(60)...date(61)]).recorded == [date(60)...date(60)])
        #expect(try await library.recordedMoments(in: [date(20)...date(30)]).recorded.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anInstantaneousWindowHasAStartAndAnHour() async throws {
        let library = try library()
        try await library.insert(frontWindow(
            id: 1, bundleID: "example", appName: "Example", windowTitle: nil, url: nil, displayID: 1,
            startDate: date(10), endDate: date(10)
        ))
        #expect(try await library.firstRecordedDate(onOrAfter: date(0)) == date(10))
        #expect(try await library.lastRecordedDate(before: date(11)) == date(10))
        #expect(try await library.frontWindows(from: date(10), to: date(10)).count == 1)
        #expect(try await library.activeHours(from: date(0), to: date(100)).count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func calendarRealignsAfterAHalfHourClockChange() async throws {
        let library = try library()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Australia/Lord_Howe"))
        let shift = try #require(calendar.timeZone.nextDaylightSavingTimeTransition(after: date(0)))
        let day = try #require(calendar.dateInterval(of: .day, for: shift))
        try await library.addMarker(at: day.end + 30)
        let hours = try await library.activeHours(from: day.start, to: day.end + 3600, timeZone: calendar.timeZone)
        #expect(hours == [day.end])
    }
}
