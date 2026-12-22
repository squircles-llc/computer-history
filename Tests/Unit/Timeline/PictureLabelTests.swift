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
        #expect(layout.unrecorded(at: date(100), pictureAt: date(100)).isEmpty)
        #expect(layout.unrecorded(at: date(100.2), pictureAt: date(100)) == [pause])
        #expect(layout.unrecorded(at: date(104.99), pictureAt: date(100)) == [pause])
        #expect(layout.unrecorded(at: date(105), pictureAt: date(105)).isEmpty)
        let line = MomentDescription.notRecordedLine(for: layout.unrecorded(at: date(102), pictureAt: date(100)))
        #expect(line == .init(symbolName: "pause.circle", text: "Recording paused"))
    }

    @Test func onlyAnInterruptionStartingWithThePictureYieldsThatInstant() {
        let start = date(100)
        let pause = paused(from: 100, to: 120)
        let older = span(SessionStateSource.displaysAsleepKind, from: 50, to: 110)
        let layout = layout(unrecorded: [older, pause])
        #expect(layout.unrecorded(at: start, pictureAt: date(99)) == [older, pause])
        #expect(layout.unrecorded(at: start, pictureAt: start) == [older])
        // A movement smaller than one tick in the library can round back to the same picture.
        let same = Date(timeIntervalSinceReferenceDate: start.timeIntervalSinceReferenceDate.nextUp)
        #expect(same.timeIntervalSince1970 == start.timeIntervalSince1970)
        #expect(layout.unrecorded(at: same, pictureAt: start) == [older])
        let after = Date(timeIntervalSince1970: start.timeIntervalSince1970.nextUp)
        #expect(layout.unrecorded(at: after, pictureAt: start) == [older, pause])
        let sound = span(SpanRecord.unavailableKind, from: 100, to: 105, identifier: SoundStateSource.soundIdentifier)
        #expect(sound.holds(start, pictureAt: start))
        #expect(span(SpanRecord.windowKind, from: 100, to: 200).holds(start, pictureAt: start))
    }

    /// A pause still going on when the timeline was loaded runs to its end, the present.
    @Test func aPauseStillOpenRunsToThePresent() {
        let pause = paused(from: 3500, to: nil)
        let layout = layout(unrecorded: [pause])
        #expect(layout.unrecorded(at: date(3599), pictureAt: nil) == [pause])
    }

    /// From 240 s a stretch is a pause on the timeline, whose own picture says that nothing was
    /// recorded: the label shows neither in it nor at its edges.
    @Test func aStretchOf240SecondsIsAGapWithoutTheLabel() {
        let layout = layout(unrecorded: [paused(from: 100, to: 340)])
        #expect(layout.gaps == [100...340])
        #expect(layout.unrecorded.isEmpty)
        for moment in [99.0, 100, 200, 340, 341] {
            #expect(layout.unrecorded(at: date(moment), pictureAt: nil).isEmpty)
        }
    }

    /// A short stretch that runs on past a pause for another reason is part of that pause.
    @Test func aStretchThatOutlastsAPauseLengthensIt() {
        let displays = span(SessionStateSource.displaysAsleepKind, from: 300, to: 400)
        let layout = layout(unrecorded: [paused(from: 0, to: 350), displays])
        #expect(layout.gaps == [0...400])
        #expect(layout.unrecorded(at: date(340), pictureAt: nil).isEmpty)
        #expect(layout.unrecorded(at: date(360), pictureAt: nil).isEmpty)
    }

    /// A short stretch that runs on past a time with no window in front is labelled where it
    /// outlasts that time.
    @Test func aStretchThatOutlastsAGapBetweenWindowsIsLabelledAfterIt() {
        let displays = span(SessionStateSource.displaysAsleepKind, from: 300, to: 400)
        let windows = [(1, 0, 100), (2, 350, 3600)].map { id, from, to in
            frontWindow(id: Int64(id), bundleID: "a", appName: "A", windowTitle: nil, url: nil, displayID: 1, startDate: date(Double(from)), endDate: date(Double(to)))
        }
        let layout = TimelineLayout(windows: windows, unrecorded: [displays], now: date(3600))
        #expect(layout.gaps == [100...350])
        #expect(layout.unrecorded(at: date(340), pictureAt: nil).isEmpty)
        #expect(layout.unrecorded(at: date(360), pictureAt: nil) == [displays])
    }

    /// When several reasons apply, the label names the one that covers the most.
    @Test func theBroadestReasonTakesPrecedence() {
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
        let deleted = span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: ActivityRecorder.logIdentifier, reason: ActivityRecorder.deletedReason)
        #expect(line([paused(from: 0, to: 1), deleted]) == "Recordings deleted")
        // Another source turned off takes no pictures with it.
        #expect(line([span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: WindowContentSource.kind, reason: "turnedOff")]) == nil)
        // Without the Accessibility permission the screen is still recorded.
        #expect(line([span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: Permission.accessibility.identifier, reason: "permissionMissing")]) == nil)
    }

    @Test func turningOffScreenRecordingDoesNotPutTheDisplayToSleep() throws {
        let screen = span(SpanRecord.unavailableKind, from: 0, to: 3, identifier: RecordingSwitch.screen.logIdentifier, reason: "turnedOff")
        let text = span(SpanRecord.unavailableKind, from: 0, to: 3, identifier: RecordingSwitch.windowText.logIdentifier, reason: "turnedOff")
        let microphone = span(SpanRecord.unavailableKind, from: 0, to: 3, identifier: Permission.microphone.identifier, reason: "excludedApp")
        let sources = [screen, text, microphone]
        let layout = layout(unrecorded: sources.filter(ActivityController.isUnrecorded))
        let line = try #require(MomentDescription.notRecordedLine(for: layout.unrecorded(at: date(1), pictureAt: date(-1))))
        #expect(line == .init(symbolName: "display", text: "Screen recording was off"))
        #expect(layout.unrecorded(at: date(3), pictureAt: date(3)).isEmpty)
        let displays = span(SessionStateSource.displaysAsleepKind, from: 0, to: 3)
        #expect(MomentDescription.notRecordedLine(for: [screen, displays])?.text == "Displays asleep")
        #expect(MomentDescription.notRecordedLine(for: [screen, paused(from: 0, to: 3)])?.text == "Recording paused")

        let moment = MomentRecord(
            date: date(1), frame: nil, spans: sources, windowText: nil, surroundings: DateInterval(start: start, duration: 3),
            sounds: [], speech: [], site: nil, events: [], markers: []
        )
        #expect(MomentDescription(moment).missing.map(\.reason) == ["Screen recording was off", "Turned off", "An excluded app was using a microphone"])
        let label = PictureLabel()
        label.show(.init(symbolName: line.symbolName, text: line.text))
        #expect(label.accessibilityRole() == .staticText)
        #expect(label.accessibilityLabel() == "Screen recording was off")
    }

    @Test func otherScreenReasonsDoNotClaimRecordingWasOff() {
        func reason(_ value: String?) -> String? {
            let screen = span(SpanRecord.unavailableKind, from: 0, to: 1, identifier: RecordingSwitch.screen.logIdentifier, reason: value)
            return MomentDescription.notRecordedLine(for: [screen])?.text
        }
        #expect(reason("permissionMissing") == "Screen not allowed in \(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings)")
        #expect(reason(nil) == LocalizedText.facts(["Screen", "Reason unknown"]))
        #expect(reason("unexpected") == LocalizedText.facts(["Screen", "unexpected"]))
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

    @Test func theReasonLeavesTheOverlayInControl() {
        let label = PictureLabel()
        #expect(label.isHidden)
        let line = MomentDescription.NotRecordedLine(symbolName: "pause.circle", text: "Recording paused")
        label.show(PictureLabel.Content(symbolName: line.symbolName, text: line.text))
        #expect(!label.isHidden)
        #expect(label.hitTest(.zero) == nil)
        #expect(label.isAccessibilityElement())
        #expect(label.accessibilityRole() == .staticText)
        #expect(label.accessibilityLabel() == "Recording paused")
        label.show(nil)
        #expect(label.isHidden)
    }
}
