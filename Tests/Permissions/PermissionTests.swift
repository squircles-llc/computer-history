import AppKit
import Testing
@testable import App

/// The permissions the app asks for: how they are named, how a change is noticed, and
/// the pane in Settings that shows them. Images go to the preview folder when one is
/// given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder) struct PermissionTests {
    @Test func theNamesAreThoseSystemSettingsShows() {
        // Every name is found in the system's bundles; none is a key given back for want of it.
        let names = Permission.allCases.compactMap(\.settingsName)
        #expect(names.count == Permission.allCases.count && names.allSatisfy { !$0.isEmpty })
        #expect(Set(names).isDisjoint(with: Permission.allCases.map { SystemSettingsNames.source(of: $0).key }))
        #expect(SystemSettingsNames.privacyAndSecurity != nil)
        #expect(Permission.allCases.allSatisfy { $0.settingsPlace == $0.settingsName })
        // The rename of macOS 27.3, on a Mac that has it.
        if ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)),
           Locale.preferredLanguages.first?.hasPrefix("en") == true {
            #expect(Permission.accessibility.settingsName == "System & App Protection Override")
            #expect(Permission.screenRecording.settingsName == "Screen & System Audio Recording")
            #expect(Permission.microphone.settingsName == "Microphone")
            #expect(Permission.systemAudio.settingsName == "System Audio Recording Only")
            #expect(SystemSettingsNames.privacyAndSecurity == "Privacy & Security")
            #expect(SystemSettingsNames.systemSettings == "System Settings")
        }
    }

    @Test(.timeLimit(.minutes(1))) func theLogNamesWhatIsMissing() async {
        let missing = Set(await PermissionStateSource { $0 == .screenRecording }.read().map(\.identifier))
        // The permissions for sound are the sound source's to report, with its reasons.
        #expect(missing == [Permission.accessibility.identifier])
        #expect(Permission.screenRecording.identifier == "screen" && Permission.accessibility.identifier == "accessibility")
    }

    @Test(.timeLimit(.minutes(1))) func aChangeIsAnnouncedOnce() async {
        var granted: Set<Permission> = [.screenRecording, .microphone, .systemAudio, .fullDiskAccess, .contacts]
        let monitor = PermissionMonitor(system: .test { granted.contains($0) }, workspace: NotificationCenter())
        #expect(monitor.missing == [.accessibility])
        @MainActor final class Count { var value = 0 }
        let count = Count()
        var announcements: Int { count.value }
        // Posted on the main thread, where the monitor runs.
        let observer = NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: monitor, queue: nil) { _ in
            MainActor.assumeIsolated { count.value += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        monitor.check()
        #expect(announcements == 0)
        granted.insert(.accessibility)
        monitor.check()
        monitor.check()
        #expect(announcements == 1)
        #expect(monitor.missing.isEmpty)
        granted = []
        monitor.check()
        #expect(announcements == 2)
        #expect(monitor.missing == Set(Permission.allCases))
    }

    /// Asking costs the system's permission service time, so only the monitor asks, when the
    /// answer can have changed, and the rest of the app reads what it last heard.
    @Test(.timeLimit(.minutes(1))) func theSystemIsAskedOnlyByTheMonitorAndOftenOnlyWhileSystemSettingsRun() async {
        var askCount = 0
        var areSettingsOpen = false
        var granted = Set(Permission.allCases)
        var system = PermissionSystem.test { granted.contains($0) }
        let state = system.state
        system.state = {
            askCount += 1
            return state($0)
        }
        system.isSettingsOpen = { areSettingsOpen }
        let workspace = NotificationCenter()
        let monitor = PermissionMonitor(system: system, workspace: workspace)
        #expect(askCount == Permission.allCases.count)
        #expect(monitor.checkInterval == PermissionMonitor.interval)

        // What was heard is read without asking, on the main actor and off it.
        granted.remove(.accessibility)
        #expect(monitor.isGranted(.accessibility) && monitor.state(of: .microphone) == .allowed)
        let states = monitor.states
        #expect(await Task.detached { states.isGranted(.accessibility) }.value)
        #expect(askCount == Permission.allCases.count)

        // Another app launches: nothing is asked. System Settings launches: asked at once, and often from then on.
        workspace.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        #expect(askCount == Permission.allCases.count)
        areSettingsOpen = true
        workspace.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        #expect(askCount == 2 * Permission.allCases.count)
        #expect(monitor.checkInterval == PermissionMonitor.intervalWhileSettingsAreOpen)
        #expect(monitor.missing == [.accessibility] && states.isGranted(.accessibility) == false)

        // It quits: what was changed last is asked about, and the timer slows again.
        granted.insert(.accessibility)
        areSettingsOpen = false
        workspace.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        #expect(monitor.missing.isEmpty)
        #expect(monitor.checkInterval == PermissionMonitor.interval)
    }

    @Test(.timeLimit(.minutes(1))) func thePaneSaysWhatIsAllowed() async throws {
        let directory = TemporaryFolder.current.appending(path: "PermissionTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PermissionTests-\(UUID().uuidString)")))
        for (name, granted) in [("missing", Set<Permission>([.screenRecording, .microphone])), ("allowed", Set(Permission.allCases))] {
            let services = AppServices(
                preferences: preferences, library: library, seeds: try await library.identifierSeeds(),
                system: .test { granted.contains($0) }
            )
            let pane = PermissionsSettingsViewController(services: services, title: "Permissions", symbolName: "hand.raised")
            let window = NSWindow(contentViewController: pane)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            pane.viewWillAppear()
            #expect(pane.statuses == Permission.allCases.map { granted.contains($0) ? "Allowed" : "Not Allowed" })
            window.setContentSize(pane.view.fittingSize)
            for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                try PreviewImage.write(pane.view, appearance: appearance, name: "settings-permissions-\(name)-\(appearanceName)")
            }
        }
    }
}

/// The menu bar menu, made before it is opened.
@MainActor @Suite(.temporaryFolder) struct StatusMenuTests {
    @Test func theMenuIsReadyBeforeItOpensAndFollowsPermissions() throws {
        let directory = TemporaryFolder.current.appending(path: "StatusMenuTests-\(UUID().uuidString)")
        var granted = Set(Permission.allCases)
        let services = AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "StatusMenuTests-\(UUID().uuidString)"))),
            library: try Library(location: LibraryLocation(directory: directory)), seeds: IdentifierSeeds(chunk: 1, frame: 1),
            system: .test { granted.contains($0) }
        )
        let controller = StatusItemController(services: services, statusBar: nil)
        let titles = { controller.menu.items.map(\.title) }
        #expect(titles().first == "Search Computer History…")
        #expect(titles().last == "Quit")

        granted.remove(.accessibility)
        services.permissions.check()
        let first = try #require(controller.menu.items.first)
        #expect(first.title == "Allow \(try #require(Permission.accessibility.settingsName))…")
        #expect(first.subtitle == Permission.accessibility.consequence)
        // Sound is not on, so its permissions are not asked for.
        granted.remove(.microphone)
        services.permissions.check()
        #expect(titles().filter { $0.hasPrefix("Allow") }.count == 1)
    }

    /// Sound is recorded only while recording is on: while Recording is off, Audio Recording
    /// is dimmed, says why, and keeps the user's choice.
    @Test func audioRecordingWaitsForRecording() throws {
        let directory = TemporaryFolder.current.appending(path: "StatusMenuTests-\(UUID().uuidString)")
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "StatusMenuTests-\(UUID().uuidString)")))
        let services = AppServices(
            preferences: preferences,
            library: try Library(location: LibraryLocation(directory: directory)), seeds: IdentifierSeeds(chunk: 1, frame: 1),
            system: .test()
        )
        let controller = StatusItemController(services: services, statusBar: nil)
        let audio = { try #require(controller.menu.items.first { $0.title == "Audio Recording" }) }
        #expect(try audio().isEnabled)
        #expect(try audio().state == .off)
        #expect(try audio().subtitle == nil)

        preferences.isRecordingEnabled = false
        #expect(try !audio().isEnabled)
        #expect(try audio().subtitle == "Turn on Recording to use Audio Recording.")
        #expect(try audio().image != nil)
        #expect(try audio().preferredImageVisibility == .visible)
        let recording = try #require(controller.menu.items.first { $0.title == "Recording" })
        #expect(recording.state == .off)
        #expect(recording.image != nil)
        #expect(recording.preferredImageVisibility == .visible)
        #expect(try audio().state == .off)
        preferences.isAudioRecordingEnabled = true
        #expect(try !audio().isEnabled)
        #expect(try audio().state == .on)

        // Sound is left off before recording is turned on, so that the test records nothing.
        preferences.isAudioRecordingEnabled = false
        preferences.isRecordingEnabled = true
        #expect(try audio().isEnabled)
        #expect(try audio().subtitle == nil)
    }
}
