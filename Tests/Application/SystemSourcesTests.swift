import AppKit
import Synchronization
import Testing
@testable import App

/// The services made in a test read the Mac they are given and no other: capture follows
/// the given permissions, takes its displays from the given screen, and hears the given
/// announcements.
@MainActor @Suite(.temporaryFolder) struct SystemSourcesTests {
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
}
