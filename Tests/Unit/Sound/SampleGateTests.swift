import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import App

/// What the screen and the Mac's sound take in around a change of what is recorded: a run
/// that ended passes nothing on, and an app just excluded has nothing more written.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SampleGateTests {
    /// Taps that keep which processes each source was given.
    final class RecordingTap: SystemSoundInput {
        var assigned: [[SoundSource: [AudioObjectID]]] = []
        var changes: [@MainActor () -> Void] = []
        var sinks: [Sink] = []
        var stops = 0
        var canStart = true

        func start(_ processes: [SoundSource: [AudioObjectID]], sink: @escaping Sink, onChange: @escaping @MainActor () -> Void) throws {
            guard canStart else { throw AudioDeviceInput.Failure(step: "Starting the test tap", status: kAudioHardwareBadDeviceError) }
            changes.append(onChange)
            sinks.append(sink)
            assigned.append(processes)
        }

        func assign(_ processes: [SoundSource: [AudioObjectID]]) throws {
            assigned.append(processes)
        }

        func stop() { stops += 1 }
    }

    /// Processes of the Mac: a music app's, a player's that goes with it, and a notes app's.
    private static let processes: [(AudioObjectID, AudioProcess.Owner)] = [
        (10, AudioProcess.Owner(processID: 100, bundleID: nil, app: ResponsibleApp.App(processID: 100, bundleID: "com.example.Music"))),
        (11, AudioProcess.Owner(processID: 101, bundleID: nil, app: ResponsibleApp.App(processID: 101, bundleID: "com.example.Player"))),
        (12, AudioProcess.Owner(processID: 102, bundleID: nil, app: ResponsibleApp.App(processID: 102, bundleID: "com.example.Notes"))),
    ]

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

    @Test func anExclusionEndsTheAppsTrackAndRetiresTheScreensGateBeforeReconfiguringInput() async throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SampleGates-\(UUID().uuidString)")))
        preferences.audioRecording = .on
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let tap = RecordingTap()
        let input = Input()
        let request = Mutex<CaptureConfiguration?>(nil)
        var system = SystemSources.test()
        system.sound.makeSystemSoundInput = { tap }
        system.sound.processes = { Self.processes }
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
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        services.activity.start()
        services.audio.synchronize()
        await services.capture.restart(after: .zero).value
        let screen = try #require(request.withLock { $0 })
        try #require(screen.isCurrent())
        #expect(tap.assigned.first == [
            .application("com.example.Music"): [10], .application("com.example.Player"): [11], .application("com.example.Notes"): [12],
        ])
        let send = try #require(tap.sinks.first)
        let rate = SoundTrack.sampleRate
        let samples: [Float] = (0..<rate).map { $0 < rate / 2 ? 0 : 0.3 }
        var checked = false
        input.whenExcluded = {
            checked = true
            #expect(!screen.isCurrent())
            // What the tap still gives of the app is not written.
            send(.application("com.example.Music"), samples, Double(rate), 0)
        }
        preferences.excludedBundleIDs = ["com.example.Music"]
        #expect(checked)
        await services.capture.restartTask?.value
        let current = try #require(request.withLock { $0 })
        #expect(current.isCurrent())
        #expect(current.excludedApps.isExcluded("maccatalyst.com.example.PLAYER"))
        // The app's processes, and those of the app that goes with it, go to no source, in the same taps.
        #expect(tap.assigned.last == [.application("com.example.Notes"): [12]])
        #expect(tap.sinks.count == 1)
        await services.audio.stop()
        #expect(try await library.soundsAwaitingText(limit: 1).isEmpty)
        await services.capture.shutDown()
        await services.activity.shutDown()
    }

    @Test func assigningProcessesToTheOldTapDoesNotCancelItsReplacement() async throws {
        let suite = "SampleGateTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.audioRecording = .on
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let tap = RecordingTap()
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        var processChange: (@MainActor @Sendable () -> Void)?
        var checks = 0
        system.sound.makeSystemSoundInput = { tap }
        var processes: [(AudioObjectID, AudioProcess.Owner)] = []
        system.sound.processes = { processes }
        system.sound.listen = { selector, action in
            if selector == kAudioHardwarePropertyProcessObjectList { processChange = action }
            return nil
        }
        system.sound.microphoneChoice = { _ in
            checks += 1
            return .record([])
        }
        let controller = AudioCaptureController(
            library: library, preferences: preferences, permissions: await PermissionMonitor(system: system.permissions, workspace: NotificationCenter(), clock: TestClock()),
            sources: system.sound, clock: clock, onSoundWritten: { _ in }, onStatusChange: { _ in }
        )
        controller.synchronize()
        #expect(controller.status.isTappingMacSound)
        let deviceChanged = try #require(tap.changes.first)
        tap.canStart = false
        deviceChanged()
        #expect(!controller.status.isTappingMacSound)
        let processesChanged = try #require(processChange)
        processes = Self.processes
        processesChanged()
        #expect(tap.assigned.count == 2)
        #expect(tap.assigned.last?[.application("com.example.Music")] == [10])
        #expect(!controller.status.isTappingMacSound)

        // A successful assignment on the old device cannot move it to the new output.
        tap.canStart = true
        func waitForCheck() async throws {
            let before = checks
            while checks == before {
                try Task.checkCancellation()
                await clock.advance(by: AudioCaptureController.microphoneCheckInterval)
            }
        }
        try await waitForCheck()
        #expect(tap.changes.count == 2)
        #expect(tap.assigned.last?[.application("com.example.Music")] == [10])
        #expect(controller.status.isTappingMacSound)
        try await waitForCheck()
        #expect(tap.changes.count == 2)
        await controller.stop()
        #expect(!controller.status.isTappingMacSound)
    }

    @Test func theMacsSoundCanRecoverWhileTheMicrophoneRequestIsOpen() async throws {
        let suite = "SampleGateTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.audioRecording = .on
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let tap = RecordingTap()
        tap.canStart = false
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        system.sound.makeSystemSoundInput = { tap }
        let held = TestSuspension()
        defer { held.release() }
        var asked = false
        system.permissions.state = { $0 == .microphone ? .notDecided : .allowed }
        system.permissions.ask = { permission in
            #expect(permission == .microphone)
            asked = true
            await held.suspendOnce()
        }
        let controller = AudioCaptureController(
            library: library, preferences: preferences, permissions: await PermissionMonitor(system: system.permissions, workspace: NotificationCenter(), clock: TestClock()),
            sources: system.sound, clock: clock, onSoundWritten: { _ in }, onStatusChange: { _ in }
        )
        controller.synchronize()
        while !asked {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(!controller.status.isTappingMacSound)
        tap.canStart = true
        while !controller.status.isTappingMacSound {
            try Task.checkCancellation()
            await clock.advance(by: AudioCaptureController.microphoneCheckInterval)
        }
        #expect(controller.status.microphonePermission == .notDecided)
        #expect(controller.status.microphones.isEmpty)
        #expect(tap.changes.count == 1)
        await controller.stop()
    }

    @Test func turningAudioOffAndOnWithoutYieldingStartsNewInputs() async throws {
        let suite = "SampleGateTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.audioRecording = .on
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let tap = RecordingTap()
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        system.sound.makeSystemSoundInput = { tap }
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let controller = services.audio
        controller.synchronize()
        services.activity.start()
        await services.activity.settle()
        preferences.audioRecording = .off
        preferences.audioRecording = .on
        #expect(tap.stops == 1)
        #expect(tap.changes.count == 2)
        #expect(controller.status.isOn)
        await services.activity.settle()
        let off = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.unavailableKind])
            .filter { $0.identifier == SoundStateSource.soundIdentifier }
        #expect(off.count == 1)
        let change = try #require(off.first)
        let end = try #require(change.endDate)
        #expect(end >= change.startDate)
        #expect(change.resolution == 0)
        preferences.isRecordingEnabled = false
        preferences.isRecordingEnabled = true
        tap.changes.first?()
        #expect(tap.stops == 2)
        #expect(tap.changes.count == 3)
        #expect(controller.status.isOn)

        // A callback from the first run can reach the recorder after the new tap opens.
        let rate = SoundTrack.sampleRate
        let samples: [Float] = (0..<rate).map { $0 < rate / 2 ? 0 : 0.3 }
        let first = try #require(tap.sinks.first)
        first(.system, samples, Double(rate), 0)
        await controller.stop()
        #expect(tap.stops == 3)
        #expect(try await library.soundsAwaitingText(limit: 1).isEmpty)

        controller.synchronize()
        let current = try #require(tap.sinks.last)
        current(.system, samples, Double(rate), 0)
        await controller.stop()
        #expect(try await library.soundsAwaitingText(limit: 1).count == 1)
        await services.capture.shutDown()
        await services.activity.shutDown()
    }
}
