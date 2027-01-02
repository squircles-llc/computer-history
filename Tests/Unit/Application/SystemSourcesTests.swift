import AppKit
import Synchronization
import Testing
@testable import App

/// The services made in a test read the Mac they are given and no other: capture follows
/// the given permissions, takes its displays from the given screen, and hears the given
/// announcements.
@MainActor @Suite(.temporaryFolder) struct SystemSourcesTests {
    /// The activity log can own the library even when the screen has never recorded.
    /// Quitting must close it without waiting for an answer to a permission request.
    @Test(.timeLimit(.minutes(1)), arguments: [PermissionState.refused, .notDecided])
    func quittingWithoutScreenAccessClosesTheLibrary(initial: PermissionState) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Quit-\(UUID())"))
        let device = DeviceIdentity(identifier: "TEST", model: "Test1,1")
        let library = try Library(location: location, device: device)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "Quit-\(UUID())")))
        let decisions = TestPermissions()
        decisions[.screenRecording] = initial
        let prompt = TestSuspension()
        defer { prompt.release() }
        var system = SystemSources.test()
        system.permissions.state = { decisions[$0] }
        system.permissions.ask = { permission in
            guard permission == .screenRecording, initial == .notDecided else {
                Issue.record("Unexpected permission request")
                return
            }
            await prompt.suspendOnce()
            decisions[permission] = .allowed
        }
        system.screen.displays = { _ in
            Issue.record("Capture started without permission or after quitting")
            return []
        }
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        services.activity.start()
        let start = services.capture.restart(after: .zero)
        if initial == .refused {
            await start.value
            #expect(services.capture.state == .needsPermission)
        } else {
            try await prompt.waitForArrival(during: start)
        }
        await services.activity.settle()
        #expect(services.recording.isLogging)

        services.beginTermination()
        await withTaskCancellationHandler {
            await services.finishTermination()
        } onCancel: {
            prompt.release()
        }
        let reopened = try Library(location: location, device: device)
        // Even a grant that arrives after the next launch cannot restart the old services.
        prompt.release()
        await start.value
        if initial == .notDecided { #expect(services.permissions.isGranted(.screenRecording)) }
        #expect(services.capture.state == .paused)
        #expect(!services.recording.isLogging)
        try await reopened.close()
    }

    /// The app is quit while a video encoder does not answer. Quitting waits for it once, for
    /// less than quitting may take, and everything else reaches the disk: the next launch finds
    /// the frames from before, and a library that is closed.
    @Test(.timeLimit(.minutes(1))) func quittingDoesNotWaitLongForAnEncoderThatIsStuck() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Quit-\(UUID())"))
        let device = DeviceIdentity(identifier: "TEST", model: "Test1,1")
        let library = try Library(location: location, device: device)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "Quit-\(UUID())")))
        let test = TestEncoders()
        defer { test.letGoOn() }
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        system.videoEncoders = test.encoders
        let level = Mutex(CGFloat(0))
        system.screen.displays = { _ in
            [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) {
                try ScreenImage(TestImages.screenImage { context in
                    context.setFillColor(gray: level.withLock { $0 }, alpha: 1)
                    context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
                })
            }]
        }
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        services.activity.start()
        await services.capture.restart(after: .zero).value
        try await wait(until: "the first image is stored") { (try? await library.identifierSeeds().frame) == 1 }
        #expect(services.capture.state == .capturing)

        test.stop(.hardware)
        level.withLock { $0 = 0.5 }
        await clock.advance(by: .seconds(preferences.captureInterval))
        try await wait(until: "the encoder has the next image") { test.isHolding }
        services.beginTermination()
        // The app waits at the priority of its main task, as here.
        let quit = Task(priority: .userInitiated) { await services.finishTermination() }
        try await test.giveUp(after: VideoEncoders.awaitedLimit)
        await quit.value
        #expect(services.capture.state == .paused)
        #expect(!services.recording.isLogging)

        let reopened = try Library(location: location, device: device)
        #expect(try await reopened.identifierSeeds().frame == 1)
        #expect(try reopened.unsealedChunks().isEmpty)
        try await reopened.close()
    }

    @Test(.timeLimit(.minutes(1))) func captureAsksOnlyTheMacItIsGiven() async throws {
        let directory = TemporaryFolder.current.appending(path: "SystemSourcesTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SystemSourcesTests-\(UUID().uuidString)")))
        let decisions = TestPermissions()
        decisions[.screenRecording] = .unknown
        var requestCount = 0
        let listCount = Mutex(0)
        let areDisplaysAsleep = Mutex(false)
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        system.permissions.state = { decisions[$0] }
        system.permissions.ask = { _ in requestCount += 1 }
        system.screen = ScreenSource(
            displays: { _ in
                listCount.withLock { $0 += 1 }
                return []
            },
            areDisplaysAsleep: { areDisplaysAsleep.withLock { $0 } }
        )
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        /// Makes a change and waits for the state it leads to; the test's time limit ends a wait for a state that never comes.
        func state(_ expected: CaptureController.State, after change: () -> Void) async throws {
            change()
            while services.capture.state != expected { try await Task.sleep(for: .milliseconds(10)) }
        }

        // While the answer is unknown there is no recording, prompt or claim of refusal.
        try await state(.checkingPermission) { services.capture.restart(after: .zero) }
        #expect(requestCount == 0)
        #expect(listCount.withLock { $0 } == 0)
        #expect(RecordingNotice.Reason(isRecordingEnabled: true, state: services.capture.state) == nil)

        // Not allowed: the user is asked through the given permissions, and no display is listed.
        decisions[.screenRecording] = .notDecided
        try await state(.needsPermission) { services.permissions.check() }
        #expect(requestCount == 1)
        #expect(listCount.withLock { $0 } == 0)

        // Allowed, as the given permissions announce: the displays come from the given screen.
        decisions[.screenRecording] = .allowed
        try await state(.capturing) { services.permissions.check() }
        #expect(listCount.withLock { $0 } == 1)
        #expect(requestCount == 1)

        // A pause and a resume are the user's; the displays are listed again.
        try await state(.paused) { preferences.isRecordingEnabled = false }
        try await state(.capturing) { preferences.isRecordingEnabled = true }
        #expect(listCount.withLock { $0 } == 2)

        // The displays sleep, as the given workspace announces and the given screen says.
        areDisplaysAsleep.withLock { $0 = true }
        system.announcements.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        // Capture looks again a second after the announcement, on the given clock.
        await clock.advance(by: .seconds(1))
        try await state(.displaysAsleep) {}
        #expect(listCount.withLock { $0 } == 2)
        await services.capture.shutDown()
    }

    /// Counterparts that the services do not read, such as another test's, change while capture
    /// starts. They do not start it again: the start under way is the one that says how it went.
    @Test func counterpartsThatAreNotReadDoNotRestartCapture() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let defaults = try #require(UserDefaults(suiteName: "Counterparts-\(UUID())"))
        let decisions = TestPermissions()
        decisions[.screenRecording] = .refused
        var system = SystemSources.test()
        system.permissions.state = { decisions[$0] }
        let services = await AppServices(
            preferences: Preferences(defaults: defaults), library: library, seeds: try await library.identifierSeeds(), system: system
        )
        let start = services.capture.restart(after: .zero)
        let others = AppCounterparts(defaults: defaults, read: { _ in [] })
        NotificationCenter.default.post(name: AppCounterparts.didChangeNotification, object: others)
        await start.value
        #expect(services.capture.state == .needsPermission)
        services.beginTermination()
        await services.finishTermination()
    }
}
