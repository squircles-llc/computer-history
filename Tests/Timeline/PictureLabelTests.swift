import AppKit
import Testing
@testable import App

/// The label on the picture in a stretch without recording too short to be a pause: where it
/// shows, what it says, and that it is read as one text.
@MainActor struct PictureLabelTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func span(_ kind: String, from start: TimeInterval, to end: TimeInterval?, identifier: String? = nil, reason: String? = nil) -> SpanRecord {
        SpanRecord(
            kind: kind, deviceID: 1, startDate: date(start), endDate: end.map(date), resolution: 0, identifier: identifier,
            value: reason.map { #"{"reason":"\#($0)"}"# } ?? "{}", source: "test"
        )
    }

    private func paused(from start: TimeInterval, to end: TimeInterval?) -> SpanRecord {
        span(SpanRecord.unavailableKind, from: start, to: end, identifier: ActivityRecorder.logIdentifier, reason: "paused")
    }

    /// One window in front throughout, as through a pause the user makes.
    private func layout(unrecorded: [SpanRecord], now: TimeInterval = 3600) -> TimelineLayout {
        let window = frontWindow(id: 1, bundleID: "a", appName: "A", windowTitle: nil, url: nil, displayID: 1, startDate: start, endDate: nil)
        return TimelineLayout(windows: [window], unrecorded: unrecorded, now: date(now))
    }

    /// Recording paused for a few seconds: the last frame before (100.0) shows no label, the
    /// moments in the pause show it, and the first frame after (105.0, where the pause ends)
    /// shows none.
    @Test func aShortPauseIsLabelledFromItsStartToItsEnd() {
        let pause = paused(from: 100.2, to: 105)
        let layout = layout(unrecorded: [pause])
        #expect(layout.gaps.isEmpty)
        #expect(layout.unrecorded(at: date(100)).isEmpty)
        #expect(layout.unrecorded(at: date(100.2)) == [pause])
        #expect(layout.unrecorded(at: date(104.99)) == [pause])
        #expect(layout.unrecorded(at: date(105)).isEmpty)
        #expect(MomentDescription.notRecordedLine(for: layout.unrecorded(at: date(102))) == .init(symbolName: "pause.circle", text: "Recording paused"))
    }

    /// A pause still going on when the timeline was loaded runs to its end, the present.
    @Test func aPauseStillOpenRunsToThePresent() {
        let pause = paused(from: 3500, to: nil)
        let layout = layout(unrecorded: [pause])
        #expect(layout.unrecorded(at: date(3599)) == [pause])
    }

    /// From 240 s a stretch is a pause on the timeline, whose own picture says that nothing was
    /// recorded: the label shows neither in it nor at its edges.
    @Test func aStretchOf240SecondsIsAGapWithoutTheLabel() {
        let layout = layout(unrecorded: [paused(from: 100, to: 340)])
        #expect(layout.gaps == [100...340])
        #expect(layout.unrecorded.isEmpty)
        for moment in [99.0, 100, 200, 340, 341] {
            #expect(layout.unrecorded(at: date(moment)).isEmpty)
        }
    }

    /// A short stretch that runs on past a pause is labelled where it outlasts the pause.
    @Test func aStretchThatOutlastsAGapIsLabelledAfterIt() {
        let displays = span(SessionStateSource.displaysAsleepKind, from: 300, to: 400)
        let layout = layout(unrecorded: [paused(from: 0, to: 350), displays])
        #expect(layout.gaps == [0...350])
        #expect(layout.unrecorded(at: date(340)).isEmpty)
        #expect(layout.unrecorded(at: date(360)) == [displays])
    }

    /// The label names the reason as the first line of the moment's info does (`MomentInfoTests`
    /// checks the info's own), the one that covers the most when several hold.
    @Test func theReasonIsTheInfosFirstLine() {
        func line(_ spans: [SpanRecord]) -> String? { MomentDescription.notRecordedLine(for: spans)?.text }
        let notRunning = span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: ActivityRecorder.logIdentifier, reason: "notRunning")
        let asleep = span(SessionStateSource.asleepKind, from: 0, to: 1)
        let displays = span(SessionStateSource.displaysAsleepKind, from: 0, to: 1)
        let screen = span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: Permission.screenRecording.identifier, reason: "captureFailed")
        #expect(line([notRunning]) == "\(LocalizedText.appName) was not running")
        #expect(line([displays, asleep]) == "Mac asleep")
        #expect(line([screen, displays]) == "Displays asleep")
        #expect(line([screen]) == "Screen could not be captured")
        #expect(line([screen, paused(from: 0, to: 1)]) == "Recording paused")
        let turnedOff = span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: Permission.screenRecording.identifier, reason: "turnedOff")
        #expect(line([turnedOff]) == "Screen turned off in Settings")
        // Another source turned off takes no pictures with it.
        #expect(line([span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: WindowContentSource.kind, reason: "turnedOff")]) == nil)
        // Without the Accessibility permission the screen is still recorded.
        #expect(line([span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: Permission.accessibility.identifier, reason: "permissionMissing")]) == nil)
    }

    /// The time an app did not run names the app the stretch records, not the build that reads
    /// the library: another app by the name it gives, this app by its name in the language it
    /// runs in.
    @Test func theTimeAnAppDidNotRunNamesThatApp() {
        func line(_ application: ApplicationIdentity) -> String? {
            let value = StateReading.encoded(ActivityRecorder.NotRunningValue(application: application))
            let stretch = SpanRecord(
                kind: SpanRecord.unavailableKind, deviceID: 1, startDate: date(0), endDate: date(1), resolution: 0,
                identifier: ActivityRecorder.logIdentifier, value: value, source: "test"
            )
            return MomentDescription.notRecordedLine(for: [stretch])?.text
        }
        #expect(line(ApplicationIdentity(bundleID: "com.example.recorder", name: "Example Recorder")) == "Example Recorder was not running")
        #expect(line(ApplicationIdentity(bundleID: ApplicationIdentity.current.bundleID, name: "Another Name")) == "\(LocalizedText.appName) was not running")
    }

    /// The label says when the picture was taken, in the info's form of a time, and VoiceOver
    /// reads it whole.
    @Test func theLabelSaysWhenThePictureWasTaken() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let formatter = MomentFormatter(now: date(86_400), calendar: calendar, locale: Locale(identifier: "en_US"))
        let picture = try #require(ISO8601DateFormatter().date(from: "2026-12-11T08:18:03Z"))
        let note = MomentDescription.pictureNote(picture, beside: picture.addingTimeInterval(2), formatter: formatter)
        #expect(note == "Picture from 8:18:03\u{202F}AM")
        let label = PictureLabel()
        #expect(label.isHidden)
        let line = MomentDescription.NotRecordedLine(symbolName: "pause.circle", text: "Recording paused")
        label.show(PictureLabel.Content(symbolName: line.symbolName, text: line.text, note: note))
        #expect(!label.isHidden)
        #expect(label.isAccessibilityElement())
        #expect(label.accessibilityRole() == .staticText)
        #expect(label.accessibilityLabel() == "Recording paused, \(note)")
        label.show(nil)
        #expect(label.isHidden)
    }
}
