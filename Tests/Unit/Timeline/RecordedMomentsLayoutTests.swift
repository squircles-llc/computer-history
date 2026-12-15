import Foundation
import Testing
@testable import App

/// The screen determines the picture and bars. Every recording counts when navigating.
struct RecordedMomentsLayoutTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000.25)

    private func window(_ id: Int64, from lower: TimeInterval, to upper: TimeInterval?) -> FrontWindowRecord {
        frontWindow(
            id: id, bundleID: "app", appName: "App", windowTitle: nil, url: nil, displayID: 1,
            startDate: start + lower, endDate: upper.map { start + $0 }
        )
    }

    private func point(_ offset: TimeInterval) -> ClosedRange<Date> {
        let date = start + offset
        return date...date
    }

    private func frame(_ offset: TimeInterval, display: UInt32 = 1) -> Library.TimelineFrame {
        Library.TimelineFrame(id: Int64(offset), date: start + offset, displayID: display)
    }

    /// What stopped the screen can change while it stays stopped: the app can open again while
    /// screen recording is off. That is one break, with no piece of a bar in it.
    @Test func aBriefInterruptionBetweenLongOnesIsPartOfOneBreak() {
        func pause(_ from: Double, _ to: Double, _ identifier: String) -> SpanRecord {
            SpanRecord(
                kind: SpanRecord.unavailableKind, deviceID: 1, startDate: start + from, endDate: start + to,
                resolution: 0, identifier: identifier, value: #"{"reason":"paused"}"#, source: "test"
            )
        }
        let disabled = RecordingSwitch.screen.logIdentifier
        let middle = pause(500, 504, ActivityRecorder.logIdentifier)
        let breaks = [pause(100, 500, disabled), middle, pause(504, 900, disabled)]
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: nil)], unrecorded: breaks,
            recorded: [point(502)], frames: [frame(100), frame(901)], now: start + 1200
        )
        #expect(layout.screenGaps == [100...900])
        #expect(layout.spans.map(\.offset) == [0, 900])
        #expect(layout.spans.map(\.duration) == [100, 300])
        #expect(layout.pictureGap(containing: 100) == nil)
        for offset in [100.001, 499, 500, 502, 504, 750, 900, 900.999] {
            #expect(layout.pictureGap(containing: offset) == 100...901)
        }
        #expect(layout.hasRecording(at: 502))
        #expect(layout.unrecorded(at: start + 502, pictureAt: nil).isEmpty)
        #expect(layout.pictureGap(containing: 901) == nil)
        #expect(layout.recording(at: start + 1000).lowerBound == start + 901)
    }

    @Test func shortInterruptionsThatTouchBreakABarTogether() {
        func layout(secondFrom: Double) -> TimelineLayout {
            let spans = [(100.0, 300.0), (secondFrom, 500.0)].map { from, to in
                SpanRecord(
                    kind: SpanRecord.unavailableKind, deviceID: 1, startDate: start + from, endDate: start + to,
                    resolution: 0, identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
                )
            }
            return TimelineLayout(windows: [window(1, from: 0, to: nil)], unrecorded: spans, now: start + 1200)
        }
        #expect(layout(secondFrom: 300).screenGaps == [100...500])
        // Recording went on in between, so each is an interruption of its own.
        #expect(layout(secondFrom: 310).screenGaps.isEmpty)
        #expect(layout(secondFrom: 310).spans.count == 1)
    }

    @Test func theBreaksThePlayheadCanBeInNextAreTheOnesBesideIt() throws {
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: 20), window(2, from: 320, to: 340), window(3, from: 720, to: 740), window(4, from: 1100, to: nil)],
            unrecorded: [], frames: [0, 20, 320, 340, 720, 740, 1100].map { frame($0) }, now: start + 1150
        )
        let first = try #require(layout.pictureGap(containing: 150))
        let second = try #require(layout.pictureGap(containing: 500))
        let third = try #require(layout.pictureGap(containing: 900))
        #expect(first.upperBound < second.lowerBound && second.upperBound < third.lowerBound)
        func nearest(_ offset: TimeInterval) -> [ClosedRange<TimeInterval>] {
            layout.pictureGaps(nearest: offset).sorted { $0.lowerBound < $1.lowerBound }
        }
        #expect(nearest(10) == [first])
        #expect(nearest(150) == [first, second])
        #expect(nearest(330) == [first, second])
        #expect(nearest(500) == [first, second, third])
        #expect(nearest(730) == [second, third])
        #expect(nearest(1120) == [third])
    }

    @Test func aBreakInsideOnePlaybackSecondEndsWithTheFirstFreshPicture() {
        let pause = SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: 1, startDate: start + 0.125, endDate: start + 0.25,
            resolution: 0, identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
        )
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: nil)], unrecorded: [pause],
            frames: [frame(0), frame(0.5)], now: start + 1000
        )
        #expect(layout.gaps.isEmpty)
        #expect(layout.pictureGap(containing: 0.125) == 0.125...0.5)
        #expect(layout.pictureGap(containing: 0.25) == 0.125...0.5)
        #expect(layout.crossesInterruption(from: start, to: start + 0.625))
        #expect(layout.pictureGap(containing: 0.5) == nil)
        #expect(layout.pictureGap(containing: 990) == nil)
        #expect(layout.recording(at: start + 990).contains(start + 0.5))
    }

    @Test func anIntervalAndAnEventDivideAPauseWithoutExtendingTheWindows() {
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: 100), window(2, from: 2000, to: nil)],
            recorded: [(start + 400)...(start + 600), point(1200.125)], now: start + 2100
        )
        #expect(layout.screenGaps == [100...2000])
        #expect(layout.spans.map(\.offset) == [0, 2000])
        #expect(layout.spans.map(\.duration) == [100, 100])
        #expect(layout.gaps == [100...400, 600...1200.125, 1200.125...2000])
        #expect(layout.nearestRecordedOffset(to: 500) == 500)
        #expect(layout.nearestRecordedOffset(to: 1100) == 1200.125)
        #expect(layout.skippingGaps(from: 500, to: 700) == 1200.125)
        #expect(layout.skippingGaps(from: 2000, to: 1700) == 1200.125)
        #expect(layout.date(at: 400) == start + 400)
        #expect(layout.date(at: 600) == Library.lastMoment(before: start + 600))
        #expect(layout.offset(ofMoment: layout.date(at: 600)) == 600)
        for offset in [400.0, 500, 600, 1200.125] {
            #expect(layout.screenGap(containing: offset) == 100...2000)
            #expect(layout.gap(containing: offset) == nil)
            #expect(layout.hasRecording(at: offset))
        }
        #expect(!layout.hasRecording(at: 800))
        // A scroll position can round to either side of an exact instant.
        for offset in [(1200.125).nextDown, 1200.125, (1200.125).nextUp] {
            #expect(layout.date(at: offset) == start + 1200.125)
            #expect(layout.hasRecording(at: offset))
            #expect(layout.gap(containing: offset) == nil)
        }
    }

    @Test func aPointAtTheEndOfASpanOwnsThatInstant() {
        let layout = TimelineLayout(
            windows: [], recorded: [start...(start + 20), point(20), point(25)], now: start + 500
        )
        #expect(layout.gaps == [25...500])
        #expect(layout.date(at: 20) == start + 20)
        #expect(layout.date(at: 25) == start + 25)
        #expect(layout.emptyStretch(containing: 22) == 20...25)
        #expect(!layout.hasRecording(at: 22))
        #expect(layout.nearestRecordedOffset(to: 22) == 22)
    }

    @Test func anEventWhenAWindowEndsCanBeSelectedWithoutAPicture() {
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: 100)], recorded: [point(100)], now: start + 500
        )
        #expect(layout.date(at: 100) == start + 100)
        #expect(layout.screenGap(containing: 100) == 100...500)
        #expect(layout.hasRecording(at: 100))
        #expect(layout.skippingGaps(from: 500, to: 499) == 100)
    }

    @Test func aRecordingStartingAtTheEndOfAWindowOwnsThatInstant() {
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: 100), window(2, from: 2000, to: nil)],
            recorded: [(start + 100)...(start + 500)], now: start + 2100
        )
        #expect(layout.date(at: 100) == start + 100)
        #expect(layout.screenGap(containing: 100) == 100...2000)
        #expect(layout.hasRecording(at: 100))
        #expect(layout.gaps == [500...2000])
    }

    @Test func theLiveEdgeKeepsItsToleranceExceptAtARecordingInAScreenBreak() {
        let ordinary = TimelineLayout(windows: [window(1, from: 0, to: nil)], now: start + 500)
        #expect(ordinary.isAtNow(499.5))
        #expect(!ordinary.isAtNow(499.49))
        let paused = TimelineLayout(
            windows: [], recorded: [point(0), point(499.625), point(499.75)], frames: [frame(499.75)], now: start + 500
        )
        #expect(paused.isAtNow(499.5))
        #expect(!paused.isAtNow(499.625))
        #expect(!paused.isAtNow(499.75))
        #expect(paused.isAtNow(500))
    }

    @Test func aPointBetweenLongGapsStopsPlaybackAfterZooming() {
        let layout = TimelineLayout(windows: [], recorded: [point(0), point(3987)], now: start + 5000)
        let scaled = 3987.0 * 0.2 / 0.2
        for offset in [3987.0, scaled, scaled.nextUp, scaled.nextDown] {
            #expect(layout.gap(containing: offset) == nil)
            #expect(layout.playbackLimit(from: offset) == start + 3987)
            #expect(layout.nearestRecordedOffset(to: offset) == offset)
        }
        #expect(layout.playbackLimit(from: 4000) == start + 4000)
    }

    @Test(.temporaryFolder) func aWindowAtOneInstantStillDividesTheJump() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Recording")))
        try await library.insert(window(1, from: 0, to: 100))
        try await library.insert(window(2, from: 600, to: 600))
        try await library.insert(window(3, from: 1200, to: nil))
        let layout = try await TimelineLayout.load(from: library, since: start, through: start + 1300, extending: nil)
        #expect(layout.gaps == [100...600, 600...1200])
        #expect(layout.nearestRecordedOffset(to: 610) == 600)
        #expect(layout.playbackLimit(from: 600) == start + 600)
    }

    @Test func anEventCanComeBeforeAnyWindowOrStandAlone() {
        let early = TimelineLayout(windows: [window(1, from: 300, to: nil)], recorded: [point(0)], now: start + 500)
        #expect(early.start == start)
        #expect(early.screenGap(containing: 0) == 0...300)
        #expect(early.screenGap(containing: 300) == nil)
        #expect(early.spans.map(\.offset) == [300])
        #expect(early.skippingGaps(from: 300, to: 299) == 0)
        #expect(early.date(at: 0) == start)
        let short = TimelineLayout(windows: [], recorded: [point(0)], now: start + 1)
        #expect(short.screenGap(containing: 0) == 0...1)
        #expect(short.screenGap(containing: 1) == 0...1)
        #expect(short.gaps.isEmpty)
        #expect(short.spans.isEmpty)
        let instant = TimelineLayout(windows: [], recorded: [point(0)], now: start)
        #expect(!instant.isEmpty)
        #expect(instant.hasRecording(at: 0))
        #expect(TimelineLayout(windows: [], now: start).isEmpty)
    }

    @Test func aScreenPauseBreaksABarEvenWhenAnotherSourceRunsThroughIt() {
        let pause = SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: 1, startDate: start + 100, endDate: start + 900,
            resolution: 0, identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
        )
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: nil)], unrecorded: [pause],
            recorded: [(start + 100)...(start + 900)], now: start + 1000
        )
        #expect(layout.gaps.isEmpty)
        #expect(layout.spans.map(\.duration) == [100, 100])
        #expect(layout.spans.map(\.offset) == [0, 900])
        #expect(layout.screenGap(containing: 500) == 100...900)
        #expect(layout.hasRecording(at: 500))
        #expect(layout.unrecorded(at: start + 500, pictureAt: nil).isEmpty)
    }

    @Test func individualFramesShowAtTheirOwnTimesOnly() {
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: 100)], recorded: [point(100), point(600), point(1000)],
            frames: [frame(100), frame(600), frame(1000)], now: start + 1000
        )
        #expect(layout.gaps == [100...600, 600...1000])
        #expect(layout.date(at: 100) == Library.lastMoment(before: start + 100))
        #expect(layout.clockDate(at: 100) == start + 100)
        #expect(layout.date(at: 600) == start + 600)
        #expect(layout.detachedFrame(at: 100) == nil)
        #expect(layout.detachedFrame(at: 600) == frame(600))
        #expect(layout.detachedFrame(at: 1000) == frame(1000))
        for offset in [100.0, 600, 1000] {
            #expect(layout.screenGap(containing: offset) == nil)
        }
        for offset in [101.0, 599, 601, 999] {
            #expect(layout.screenGap(containing: offset) != nil)
            #expect(layout.detachedFrame(at: offset) == nil)
        }
    }

    @Test func detachedPicturesHoldOnlyThroughTheNextFrameOnThatDisplay() {
        let pause = SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: 1, startDate: start + 15, endDate: start + 20,
            resolution: 0, identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"paused"}"#, source: "test"
        )
        let frames = [frame(0), frame(3, display: 2), frame(10), frame(30), frame(270), frame(300, display: 3)]
        let layout = TimelineLayout(
            windows: [], unrecorded: [pause], recorded: frames.map { $0.date...$0.date },
            frames: frames, now: start + 500
        )
        #expect(layout.detachedFrame(at: 2) == frame(0))
        #expect(layout.detachedFrame(at: 3) == frame(3, display: 2))
        #expect(layout.detachedFrame(at: 4) == frame(0))
        #expect(layout.hasRecording(at: 4))
        #expect(layout.emptyStretch(containing: 4) == nil)
        #expect(layout.screenGap(containing: 4) == nil)
        #expect(layout.gaps == [30...270])
        for offset in [16.0, 100, 290, 350] {
            #expect(layout.detachedFrame(at: offset) == nil)
            #expect(layout.screenGap(containing: offset) != nil)
            #expect(!layout.hasRecording(at: offset))
        }
    }

    @Test func anHourOfFramesWithoutAWindowScrubsWithoutFlicker() {
        let frames = stride(from: 0.0, through: 3600.0, by: 2).map { frame($0) }
        let layout = TimelineLayout(
            windows: [], recorded: frames.map { $0.date...$0.date }, frames: frames, now: start + 3600
        )
        #expect(layout.spans.isEmpty)
        #expect(layout.gaps.isEmpty)
        let missing = stride(from: 0.0, to: 3600.0, by: 2).filter { offset in
            layout.detachedFrame(at: offset + 1) != frame(offset) || layout.screenGap(containing: offset + 1) != nil
        }
        #expect(missing.isEmpty)
    }

    @Test func adjacentWindowsDoNotLendTheirPicturesToADetachedRun() {
        let frames = [frame(100), frame(200), frame(300), frame(400)]
        let layout = TimelineLayout(
            windows: [window(1, from: 0, to: 100), window(2, from: 400, to: nil)],
            recorded: frames.map { $0.date...$0.date }, frames: frames, now: start + 600
        )
        #expect(layout.screenGap(containing: 150) != nil)
        #expect(layout.detachedFrame(at: 250) == frame(200))
        #expect(layout.screenGap(containing: 350) != nil)
    }

    @Test(.temporaryFolder) func anIdleCommitDoesNotInvalidateTheBarAtNow() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Recording")))
        try await library.insert(window(1, from: 0, to: 896))
        try await library.commit()
        // The read reaches before the first window, but nothing there extends the timeline.
        let initial = try await TimelineLayout.load(from: library, since: start - 3600, through: start + 900, extending: nil)
        #expect(initial.screenGaps.isEmpty)
        #expect(initial.start == start)
        try await library.commit()
        let next = try await TimelineLayout.load(from: library, since: start - 3600, through: start + 901, extending: initial)
        #expect(next.extendedFrom == initial.end)
        #expect(next.spans.last?.end == start + 901)
        #expect(next.spans.last?.id == initial.spans.last?.id)
    }

    @Test(.temporaryFolder) func aClockTickFindsNewAndBackdatedRecordings() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Recording")))
        try await library.addMarker(at: start)
        let initial = try await TimelineLayout.load(from: library, since: start - 1, through: start + 900, extending: nil)
        #expect(initial.start == start)
        #expect(initial.gaps == [0...900])
        try await library.addMarker(at: start + 1000)
        let extended = try await TimelineLayout.load(from: library, since: start - 1, through: start + 1300, extending: initial)
        #expect(extended.gaps == [0...1000, 1000...1300])
        // A second reader checking an older date cannot hide this import.
        _ = try await library.recordedMoments(in: [start...(start + 10)])
        try await library.addMarker(at: start + 500)
        let imported = try await TimelineLayout.load(from: library, since: start - 1, through: start + 1301, extending: extended)
        #expect(imported.extendedFrom == extended.end)
        #expect(imported.gaps == [0...500, 500...1000, 1000...1301])
        try await library.deleteMarker(at: start)
        let deleted = try await TimelineLayout.load(from: library, since: start - 1, through: start + 1302, extending: imported)
        #expect(deleted.start == start + 500)
        #expect(deleted.gaps == [0...500, 500...802])
    }

    @Test(.temporaryFolder) func extendingAcrossTheEndOfASpanMatchesAFreshRead() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Recording")))
        let device = try await library.deviceID(identifier: "device", model: "Test")
        try await library.insert(SpanRecord(
            kind: SpanRecord.appFocusKind, deviceID: device, startDate: start, endDate: start + 400,
            resolution: 0, identifier: nil, value: #"{"bundleID":"example"}"#, source: "test"
        ))
        let initial = try await TimelineLayout.load(from: library, since: start - 10, through: start + 399, extending: nil)
        #expect(initial.hasRecording(at: 399))
        let edge = try await TimelineLayout.load(from: library, since: start - 10, through: start + 400, extending: initial)
        let brief = try await TimelineLayout.load(from: library, since: start - 10, through: start + 639, extending: edge)
        #expect(brief.gaps.isEmpty)
        #expect(brief.emptyStretch(containing: 401) == 400...639)
        let extended = try await TimelineLayout.load(from: library, since: start - 10, through: start + 640, extending: brief)
        let fresh = try await TimelineLayout.load(from: library, since: start - 10, through: start + 640, extending: nil)
        #expect(extended.extendedFrom == brief.end)
        #expect(extended.gaps == [400...640])
        #expect(extended.gaps == fresh.gaps)
        #expect(extended.screenGaps == fresh.screenGaps)
        #expect(extended.date(at: 400) == fresh.date(at: 400))
        #expect(extended.date(at: 400) == Library.lastMoment(before: start + 400))
        #expect(!extended.hasRecording(at: 640))
    }
}
