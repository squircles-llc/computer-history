import Foundation
import Synchronization
import Testing
@testable import App

/// The Mac's sound leaves out a browser while it has a private window open, as it leaves out
/// an excluded app.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct PrivateWindowSoundTests {
    /// A tap that keeps what it was asked to leave out.
    final class RecordingTap: SystemSoundInput {
        var leftOut: [Set<String>] = []
        var changes: [@MainActor () -> Void] = []
        var sinks: [AudioDeviceInput.Sink] = []
        var stops = 0
        let exclusions = AsyncStream.makeStream(of: Set<String>.self)

        func start(excluding excludedBundleIDs: Set<String>, sink: @escaping AudioDeviceInput.Sink, onChange: @escaping @MainActor () -> Void) throws {
            changes.append(onChange)
            sinks.append(sink)
            leftOut.append(excludedBundleIDs)
        }

        func stop() { stops += 1 }

        func exclude(_ excludedBundleIDs: Set<String>) throws {
            leftOut.append(excludedBundleIDs)
            exclusions.continuation.yield(excludedBundleIDs)
        }
    }

    /// The tap and screen can deliver samples on their own threads during input configuration.
    private final class Input: InputEventSource {
        var whenExcluded: () -> Void = {}
        func start(handler: @escaping (InputEvent, Date) -> Void) {}
        func restart() {}
        func stop() {}
        func configure(_ choices: RecordingConfiguration, at uptime: TimeInterval) {
            if !choices.excludedBundleIDs.isEmpty { whenExcluded() }
        }
    }

    @Test func anExclusionRetiresBothSampleGatesBeforeReconfiguringInput() async throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SampleGates-\(UUID().uuidString)")))
        preferences.audioRecording = .on
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let tap = RecordingTap()
        let input = Input()
        let request = Mutex<CaptureConfiguration?>(nil)
        var system = SystemSources.test()
        system.sound.makeSystemSoundInput = { tap }
        system.screen.displays = { configuration in
            request.withLock { $0 = configuration }
            return [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }]
        }
        let activity = system.activity
        system.activity = {
            var sources = activity()
            sources.input = input
            sources.counterparts = { _ in ["com.example.Player"] }
            return sources
        }
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        services.activity.start()
        services.audio.synchronize()
        await services.capture.restart(after: .zero).value
        let screen = try #require(request.withLock { $0 })
        try #require(screen.isCurrent())
        let send = try #require(tap.sinks.first)
        let rate = SoundTrack.sampleRate
        let samples: [Float] = (0..<rate).map { $0 < rate / 2 ? 0 : 0.3 }
        var checked = false
        input.whenExcluded = {
            checked = true
            #expect(!screen.isCurrent())
            send(samples, Double(rate), 0)
        }
        preferences.excludedBundleIDs = ["com.example.Music"]
        #expect(checked)
        await services.capture.restartTask?.value
        let current = try #require(request.withLock { $0 })
        #expect(current.isCurrent())
        #expect(current.excludedApps.isExcluded("maccatalyst.com.example.PLAYER"))
        #expect(tap.leftOut.last == current.excludedApps.identifiers)
        #expect(tap.sinks.count == 2)
        await services.audio.stop()
        #expect(try await library.soundsAwaitingText(limit: 1).isEmpty)
        await services.capture.shutDown()
        await services.activity.shutDown()
    }

    @Test func turningAudioOffAndOnWithoutYieldingStartsNewInputs() async throws {
        let suite = "PrivateWindowSoundTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.audioRecording = .on
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let tap = RecordingTap()
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        system.sound.makeSystemSoundInput = { tap }
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let controller = services.audio
        controller.synchronize()
        preferences.audioRecording = .off
        preferences.audioRecording = .on
        #expect(tap.stops == 1)
        #expect(tap.changes.count == 2)
        #expect(controller.status.current.isOn)
        preferences.isRecordingEnabled = false
        preferences.isRecordingEnabled = true
        tap.changes.first?()
        #expect(tap.stops == 2)
        #expect(tap.changes.count == 3)
        #expect(controller.status.current.isOn)

        // A callback from the first run can reach the recorder after the new tap opens.
        let rate = SoundTrack.sampleRate
        let samples: [Float] = (0..<rate).map { $0 < rate / 2 ? 0 : 0.3 }
        let first = try #require(tap.sinks.first)
        first(samples, Double(rate), 0)
        await controller.stop()
        #expect(tap.stops == 3)
        #expect(try await library.soundsAwaitingText(limit: 1).isEmpty)

        controller.synchronize()
        let current = try #require(tap.sinks.last)
        current(samples, Double(rate), 0)
        await controller.stop()
        #expect(try await library.soundsAwaitingText(limit: 1).count == 1)
        await services.capture.shutDown()
    }

    @Test func aBrowserWithAPrivateWindowIsLeftOutOfTheMacsSound() async throws {
        let suite = "PrivateWindowSoundTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.isRecordingEnabled = true
        preferences.audioRecording = .on
        preferences.excludedBundleIDs = ["com.example.secret"]
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let tap = RecordingTap()
        let browsers = Mutex<Set<String>>([])
        var sources = SystemSources.test().sound
        sources.makeSystemSoundInput = { tap }
        sources.privateWindowBrowsers = { browsers.withLock { $0 } }
        let clock = TestClock()
        let controller = AudioCaptureController(
            library: library, preferences: preferences, permissions: PermissionMonitor(system: .test { _ in true }, workspace: NotificationCenter()),
            sources: sources, clock: clock, status: SoundCaptureStatusBox(), onSoundWritten: { _ in }, onStatusChange: {}
        )
        controller.synchronize()
        let excluded = ExcludedApps(["com.example.secret"], counterparts: { _ in [] })
        #expect(tap.leftOut == [excluded.identifiers])

        // A private window opens: the browser is left out at the next look.
        browsers.withLock { $0 = ["com.google.Chrome"] }
        await clock.advance(by: AudioCaptureController.microphoneCheckInterval)
        var changes = tap.exclusions.stream.makeAsyncIterator()
        try #require(await changes.next() != nil)
        #expect(tap.leftOut.last == excluded.identifiers.union(["com.google.Chrome"]))

        // The excluded apps changed: the browser stays left out beside them.
        preferences.excludedBundleIDs = []
        controller.synchronize()
        #expect(tap.leftOut.last == ["com.google.Chrome"])
        await controller.stop()
    }
}
