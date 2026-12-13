import Foundation
import Synchronization
import Testing
@testable import App

/// A source the user turns off records nothing from the moment of asking, its stretch is
/// kept as not available for it alone, and the rest records on.
@Suite(.temporaryFolder) struct RecordingSwitchTests {
    @Test(.timeLimit(.minutes(1))) func aProducerThatNeverArrivesEndsTheWait() async {
        let held = TestSuspension()
        defer { held.release() }
        await #expect(throws: TestSuspension.ProducerFinished.self) {
            try await held.waitForArrival(during: Task {})
        }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingTheWaitReleasesALateProducer() async {
        let held = TestSuspension()
        let finish = AsyncStream.makeStream(of: Void.self)
        defer {
            finish.continuation.finish()
            held.release()
        }
        let producer = Task {
            for await _ in finish.stream { break }
            await held.suspendOnce()
        }
        let wait = Task { try await held.waitForArrival(during: producer) }
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
        finish.continuation.yield()
        await producer.value
    }

    private struct Value: Encodable {
        let name: String
    }

    /// A source with a switch, which counts its reads and whether it is listened to.
    private final class SwitchedSource: StateSource, @unchecked Sendable {
        let kinds: Set<String>
        let recordingSwitch: RecordingSwitch? = .windowText
        let readings: [StateReading]
        private(set) var readCount = 0
        private(set) var isListening = false
        init(kind: String = WindowContentSource.kind) {
            kinds = [kind]
            readings = [StateReading(kind: kind, value: Value(name: "Text"))]
        }

        func read() async -> [StateReading] {
            readCount += 1
            return readings
        }
        func startListening(announcing announce: @escaping @Sendable (Set<String>) -> Void) { isListening = true }
        func stopListening() { isListening = false }
    }

    /// A source without a switch.
    private final class Source: StateSource, @unchecked Sendable {
        let kinds: Set<String> = ["test"]
        func read() async -> [StateReading] { [StateReading(kind: "test", value: Value(name: "On"))] }
    }

    private let device = DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1")

    @Test(.timeLimit(.minutes(1))) func aSourceTurnedOffIsNotReadAndIsKeptAsNotAvailable() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let switched = SwitchedSource(), other = Source()
        let recorder = ActivityRecorder(library: library, sources: [switched, other], device: device, clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        #expect(switched.isListening)

        recorder.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.windowText, .typedText])
        await recorder.drain()
        let reads = switched.readCount
        #expect(!switched.isListening)
        recorder.refresh()
        #expect(await recorder.read(switched, at: Date()).isEmpty)
        await recorder.drain()
        #expect(switched.readCount == reads)
        // An event of a source turned off is not stored.
        recorder.record(event: InputEventRecorder.typedTextKind, identifier: nil, value: Value(name: "unseen"))
        await recorder.drain()

        recorder.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [])
        await recorder.drain()
        #expect(switched.isListening)
        await recorder.stop()

        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        let text = spans.filter { $0.kind == WindowContentSource.kind }
        // The text's state ended when its source was turned off and began again when it was on.
        #expect(text.count == 2)
        let off = spans.filter { $0.kind == SpanRecord.unavailableKind && $0.value == #"{"reason":"turnedOff"}"# }
        #expect(Set(off.map(\.identifier)) == [WindowContentSource.kind, InputEventRecorder.typedTextKind])
        let gap = try #require(off.first { $0.identifier == WindowContentSource.kind })
        #expect(gap.resolution == 0)
        #expect(try #require(text.first?.endDate) == gap.startDate)
        #expect(gap.endDate == text.last?.startDate)
        // The rest recorded throughout.
        #expect(spans.filter { $0.kind == "test" }.count == 1)
        #expect(try await library.events(from: .distantPast, to: .distantFuture).isEmpty)
        // Without pictures only while the screen is off: a source turned off takes no pictures with it.
        #expect(!off.contains(where: ActivityController.isUnrecorded))
    }

    /// Holds the second read so a switch can change before it returns.
    private final class HeldSource: StateSource {
        let recordingSwitch: RecordingSwitch?
        let kind: String
        var kinds: Set<String> { [kind] }
        let suspended = TestSuspension()
        private let reads = Mutex(0)
        var count: Int { reads.withLock { $0 } }

        init(_ kind: String, controlledBy source: RecordingSwitch) {
            self.kind = kind
            recordingSwitch = source
        }

        func read() async -> [StateReading] {
            let number = reads.withLock { $0 += 1; return $0 }
            if number == 2 { await suspended.suspendOnce() }
            return [StateReading(
                kind: kind, identifier: String(number), value: NowPlayingValue(bundleID: "editor", title: String(number)),
                began: number > 1 ? .distantPast : nil, bundleID: "editor"
            )]
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [WindowContentSource.kind, SelectionStateSource.kind, SpanRecord.nowPlayingKind])
    func aReadThatStraddlesASwitchIsDiscarded(_ kind: String) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let source: RecordingSwitch = kind == SpanRecord.nowPlayingKind ? .nowPlaying : .windowText
        let held = HeldSource(kind, controlledBy: source)
        let recorder = ActivityRecorder(library: library, sources: [held], device: device, clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        recorder.refresh()
        defer { held.suspended.release() }
        try await held.suspended.waitForArrival(during: recorder.submitted())
        let off = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 1)
        let on = off.addingTimeInterval(2)
        recorder.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [source], at: off)
        recorder.configure(isPaused: false, excludedBundleIDs: [], at: on)
        held.suspended.release()
        await recorder.drain()
        // A delayed sample cannot move the last change of this kind backward.
        _ = await recorder.read(held, at: off.addingTimeInterval(-10))
        await recorder.stop()
        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        let readings = spans.filter { $0.kind == kind }
        #expect(readings.map(\.identifier) == ["1", "3", "4"])
        #expect(readings.first?.endDate == off)
        #expect(readings.dropFirst().map(\.startDate) == [on, on])
        #expect(spans.allSatisfy { ($0.endDate ?? .distantPast) >= $0.startDate })
        let gap = try #require(spans.first { $0.identifier == source.logIdentifier })
        #expect(gap.startDate == off && gap.endDate == on)
    }

    @Test(.timeLimit(.minutes(1))) func aPendingRefreshDoesNotStartAnotherReadAfterPauseOrExclusion() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let held = HeldSource(WindowContentSource.kind, controlledBy: .windowText)
        let selection = SwitchedSource(kind: SelectionStateSource.kind)
        let recorder = ActivityRecorder(library: library, sources: [held, selection], device: device, clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        recorder.refresh()
        defer { held.suspended.release() }
        try await held.suspended.waitForArrival(during: recorder.submitted())
        let excluded = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 1)
        let paused = excluded.addingTimeInterval(2)
        recorder.configure(isPaused: false, excludedBundleIDs: ["editor"], at: excluded)
        recorder.configure(isPaused: true, excludedBundleIDs: ["editor"], at: paused)
        held.suspended.release()
        await recorder.stop()
        #expect(selection.readCount == 1)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        #expect(spans.first { $0.identifier == "1" }?.endDate == excluded)
        #expect(spans.first { $0.identifier == ActivityRecorder.logIdentifier }?.startDate == paused)
        #expect(!spans.contains { $0.identifier == "2" })
    }

    @Test func theScreenTurnedOffIsAStretchWithoutPictures() {
        let span = SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: 1, startDate: Date(), endDate: nil, resolution: 0,
            identifier: RecordingSwitch.screen.logIdentifier, value: #"{"reason":"turnedOff"}"#, source: "test"
        )
        #expect(ActivityController.isUnrecorded(span))
    }

    /// Each source is on until the user turns it off, and a switch changes its preference alone.
    @MainActor @Test func everySourceIsOnUntilTurnedOff() throws {
        let defaults = try #require(UserDefaults(suiteName: "RecordingSwitchTests-\(UUID().uuidString)"))
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.turnedOffSources.isEmpty)
        preferences.setRecords(.nowPlaying, false)
        #expect(preferences.turnedOffSources == [.nowPlaying])
        #expect(defaults.object(forKey: "recordsNowPlaying") as? Bool == false)
        // The stored names of the switches that came before are kept.
        defaults.set(false, forKey: "recordsTypedText")
        #expect(!preferences.records(.typedText))
    }
}
