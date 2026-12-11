import AppKit
import Testing
import UserNotifications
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
            #expect(SystemSettingsNames.filesAndFolders == "Files & Folders")
            #expect(Permission.notifications.settingsName == "Notifications")
            #expect(SystemSettingsNames.notificationsOnDesktop == "Desktop")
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
        var granted: Set<Permission> = [.screenRecording, .microphone, .systemAudio, .fullDiskAccess, .contacts, .notifications]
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

    /// Allowing always shows the user something: the system's request while the system
    /// still shows one, the list in System Settings otherwise.
    @Test func allowingAsksWhileTheSystemStillAsksAndOpensTheListOtherwise() {
        for permission in Permission.allCases {
            #expect(permission.steps(in: .allowed) == [.openSettings])
            #expect(permission.steps(in: .refused) == [.openSettings])
        }
        for permission: Permission in [.screenRecording, .microphone, .systemAudio, .contacts, .notifications] {
            #expect(permission.steps(in: .notDecided) == [.ask])
        }
        // macOS 27.3 does not show Accessibility's request; Full Disk Access has none.
        #expect(Permission.accessibility.steps(in: .notDecided) == [.ask, .openSettings])
        #expect(Permission.fullDiskAccess.steps(in: .notDecided) == [.openSettings])
    }

    /// Full Disk Access is given in the list of apps that says what each may read, which
    /// its link opens, and its row says the steps of that list.
    @Test func fullDiskAccessIsAllowedInTheListOfFilesAndFolders() throws {
        #expect(Permission.fullDiskAccess.settingsURL.absoluteString == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders")
        // Every other permission opens a list of its own.
        #expect(Set(Permission.allCases.map(\.settingsURL)).count == Permission.allCases.count)
        let list = try #require(SystemSettingsNames.filesAndFolders)
        #expect(list != SystemSettingsNames.filesAndFoldersSource.key)
        let name = try #require(Permission.fullDiskAccess.settingsName)
        let steps = "To allow it, click the Add button (+) below the list in \(list), choose Computer History, then turn on \(name)."
        #expect(Permission.fullDiskAccess.advice(in: .refused) == steps && Permission.fullDiskAccess.advice(in: .notDecided) == steps)
        #expect(Permission.fullDiskAccess.advice(in: .allowed) == nil)
        #expect(Permission.allCases.filter { $0.advice(in: .refused) != nil } == [.fullDiskAccess])
    }

    /// Notifications are a permission like the others: their state is what the system's
    /// notification centre says, and one that is allowed without being shown is said so.
    @Test func notificationsAreAllowedShownOrNot() throws {
        let state = Permission.notificationState
        #expect(state(.notDetermined, .none) == .notDecided && state(.notDetermined, .banner) == .notDecided)
        #expect(state(.denied, .banner) == .refused)
        #expect(state(.authorized, .banner) == .allowed && state(.authorized, .alert) == .allowed)
        // Allowed with nothing shown on the desktop, or on trial: delivered, not shown.
        #expect(state(.authorized, .none) == .limited)
        #expect(state(.provisional, .banner) == .limited)
        #expect(PermissionState.limited.isGranted && PermissionState.allowed.isGranted)
        #expect(!PermissionState.refused.isGranted && !PermissionState.notDecided.isGranted)

        // The request while the user has not decided; the app's page in Notifications otherwise.
        #expect(Permission.notifications.steps(in: .notDecided) == [.ask])
        for decided: PermissionState in [.allowed, .limited, .refused] {
            #expect(Permission.notifications.steps(in: decided) == [.openSettings])
        }
        let identifier = try #require(Bundle.main.bundleIdentifier)
        #expect(Permission.notifications.settingsURL.absoluteString == "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(identifier)")

        // Nothing is recorded with them, so only Settings says they are missing.
        #expect(Permission.allCases.filter { !$0.isForRecording } == [.fullDiskAccess, .contacts, .notifications])
        let place = try #require(Permission.notifications.settingsName)
        let desktop = try #require(SystemSettingsNames.notificationsOnDesktop)
        #expect(Permission.notifications.advice(in: .limited) == "Notifications from Computer History are not shown on the desktop when they arrive. To see them, select \(desktop) for Computer History in \(place).")
        #expect(Permission.allCases.filter { $0.advice(in: .limited) != nil } == [.notifications])
        #expect(Permission.notifications.advice(in: .allowed) == nil && Permission.notifications.advice(in: .refused) == nil)
    }

    /// The monitor counts notifications that are delivered without being shown as given,
    /// the menu and the icon say nothing of notifications, and Settings says both.
    @Test(.timeLimit(.minutes(1))) func notificationsMissingOrNotShownAreSaidInSettingsOnly() async throws {
        @MainActor final class Record { var asked: [Permission] = []; var opened: [Permission] = [] }
        let record = Record()
        var notifications = PermissionState.notDecided
        var system = SystemSources.test()
        system.permissions.state = { $0 == .notifications ? notifications : .allowed }
        system.permissions.ask = { record.asked.append($0) }
        system.permissions.openSettings = { record.opened.append($0) }
        let directory = TemporaryFolder.current.appending(path: "PermissionTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PermissionTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let controller = StatusItemController(services: services, statusBar: nil)
        let pane = PermissionsSettingsViewController(services: services, title: "Permissions", symbolName: "hand.raised")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let index = try #require(Permission.allCases.firstIndex(of: .notifications))
        let button = try #require(pane.allowButtons.last)
        #expect(index == Permission.allCases.count - 1)

        // Not decided: missing, said in Settings, where the button shows the system's request.
        pane.viewWillAppear()
        #expect(services.permissions.missing == [.notifications])
        #expect(!controller.menu.items.contains { $0.title.hasPrefix("Allow") } && !controller.icon.needsAttention)
        #expect(pane.statuses[index] == "Not Allowed" && button.title == "Allow…")
        #expect(pane.notes[index] == Permission.notifications.purpose)
        button.sendAction(button.action, to: button.target)
        while record.asked.isEmpty { await Task.yield() }
        #expect(record.asked == [.notifications] && record.opened.isEmpty)

        // Allowed but not shown: given, and the row says what the user does not see.
        notifications = .limited
        services.permissions.check()
        #expect(services.permissions.missing.isEmpty && services.permissions.isGranted(.notifications))
        #expect(pane.statuses[index] == "Allowed" && button.title == "Open \(SystemSettingsNames.systemSettings)")
        #expect(pane.notes[index] == [Permission.notifications.purpose, try #require(Permission.notifications.advice(in: .limited))].joined(separator: " "))

        // Turned off: the button opens the app's page in Notifications.
        notifications = .refused
        services.permissions.check()
        #expect(pane.statuses[index] == "Not Allowed" && pane.notes[index] == Permission.notifications.purpose)
        #expect(!controller.menu.items.contains { $0.title.hasPrefix("Allow") } && !controller.icon.needsAttention)
        button.sendAction(button.action, to: button.target)
        #expect(record.opened == [.notifications] && record.asked == [.notifications])
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            notifications = .limited
            services.permissions.check()
            window.setContentSize(pane.view.fittingSize)
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-permissions-notifications-not-shown-\(appearanceName)")
        }
    }

    /// The system's notification centre answers, off the main thread, without a request.
    @Test(.liveSystem, .timeLimit(.minutes(1))) func theNotificationCentreAnswers() {
        let clock = ContinuousClock()
        var state = PermissionState.notDecided
        let first = clock.measure { state = Permission.notifications.state }
        let later = clock.measure { for _ in 0..<20 { _ = Permission.notifications.state } } / 20
        print("Notifications: \(state), first read \(first), later reads \(later) each")
    }

    /// The row of the Mac's sound says what is recorded, and why macOS lists it apart from
    /// the screen's list, in a sentence each.
    @Test func theRowOfSystemAudioSaysWhatItRecordsAndWhyItIsListedApart() throws {
        let screen = try #require(Permission.screenRecording.settingsName)
        #expect(Permission.systemAudio.purpose == "Records the sound the Mac plays while Audio is on. macOS lists it apart from \(screen) because Computer History records sound separately from the screen.")
    }

    @Test(.timeLimit(.minutes(1))) func allowingActsOnWhatHoldsNow() async {
        @MainActor final class Record { var asked: [Permission] = []; var opened: [Permission] = [] }
        let record = Record()
        var states = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, PermissionState.allowed) })
        var system = PermissionSystem.test { _ in true }
        system.state = { states[$0] ?? .refused }
        system.ask = { permission in
            record.asked.append(permission)
            // Answering the request decides.
            states[permission] = .allowed
        }
        system.openSettings = { record.opened.append($0) }
        let monitor = PermissionMonitor(system: system, workspace: NotificationCenter())

        // The monitor last heard "allowed"; the microphone has since been reset to not decided.
        states[.microphone] = .notDecided
        monitor.allow(.microphone)
        while record.asked.isEmpty { await Task.yield() }
        #expect(record.asked == [.microphone] && record.opened.isEmpty)
        while monitor.state(of: .microphone) != .allowed { await Task.yield() }

        // Turned off: the system asks no more, so the list is opened.
        states[.screenRecording] = .refused
        monitor.allow(.screenRecording)
        #expect(record.opened == [.screenRecording] && record.asked == [.microphone])

        // Allowed: the list is where it is taken away.
        monitor.allow(.contacts)
        #expect(record.opened == [.screenRecording, .contacts])

        // Full Disk Access is never asked for.
        states[.fullDiskAccess] = .notDecided
        monitor.allow(.fullDiskAccess)
        #expect(record.opened.last == .fullDiskAccess && !record.asked.contains(.fullDiskAccess))

        // What asks on its own asks only while the user has not decided.
        states[.contacts] = .refused
        monitor.check()
        #expect(await monitor.ask(.contacts) == .refused)
        states[.systemAudio] = .notDecided
        monitor.check()
        #expect(await monitor.ask(.systemAudio) == .allowed)
        #expect(record.asked == [.microphone, .systemAudio])
    }

    /// The microphone and the Mac's sound are wanted only while Audio is on. With Audio off
    /// the app shows no request for them, and neither the menu nor the menu bar icon says
    /// they are missing; Settings still lists them, and allows them when asked to.
    @Test(.timeLimit(.minutes(1))) func thePermissionsForSoundAreAskedForOnlyWhileAudioIsOn() async throws {
        @MainActor final class Record { var asked: [Permission] = [] }
        let record = Record()
        var states = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, PermissionState.allowed) })
        states[.microphone] = .notDecided
        states[.systemAudio] = .notDecided
        var system = SystemSources.test()
        system.permissions.state = { states[$0] ?? .refused }
        system.permissions.ask = { record.asked.append($0) }
        let directory = TemporaryFolder.current.appending(path: "PermissionTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PermissionTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let controller = StatusItemController(services: services, statusBar: nil)
        let allowItems = { controller.menu.items.map(\.title).filter { $0.hasPrefix("Allow") } }

        // Audio is off, as at a first launch.
        #expect(!preferences.isAudioRecordingEnabled)
        services.audio.synchronize()
        for _ in 0..<100 { await Task.yield() }
        #expect(record.asked.isEmpty)
        #expect(allowItems().isEmpty)
        #expect(!controller.icon.needsAttention)

        // Settings lists both as they are, and its button shows the system's request.
        let pane = PermissionsSettingsViewController(services: services, title: "Permissions", symbolName: "hand.raised")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        pane.viewWillAppear()
        #expect(pane.statuses == Permission.allCases.map { $0.isForSound ? "Not Allowed" : "Allowed" })
        let buttons = pane.allowButtons
        try #require(buttons.map(\.title) == Permission.allCases.map { $0.isForSound ? "Allow…" : "Open \(SystemSettingsNames.systemSettings)" })
        let microphone = buttons[try #require(Permission.allCases.firstIndex(of: .microphone))]
        microphone.sendAction(microphone.action, to: microphone.target)
        while record.asked.isEmpty { await Task.yield() }
        #expect(record.asked == [.microphone])
        #expect(allowItems().isEmpty && !controller.icon.needsAttention)

        // Audio on: the microphone is asked for, and what is missing is said.
        record.asked = []
        preferences.isAudioRecordingEnabled = true
        while record.asked.isEmpty { await Task.yield() }
        #expect(record.asked == [.microphone])
        #expect(allowItems() == [Permission.microphone, .systemAudio].map { "Allow \($0.settingsPlace)…" })
        #expect(controller.icon.needsAttention)

        // Audio off again: nothing is said to be missing.
        preferences.isAudioRecordingEnabled = false
        while services.audio.status.current.isOn { await Task.yield() }
        #expect(allowItems().isEmpty && !controller.icon.needsAttention)
        await services.audio.stop()
    }

    /// The permission service tells the states apart as System Settings shows them.
    @Test(.liveSystem) func thePermissionServiceAnswers() {
        for permission: Permission in [.screenRecording, .accessibility, .systemAudio] {
            #expect(PermissionService.preflight(permission) != nil)
        }
        #expect(PermissionService.preflight(.microphone) == nil)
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
