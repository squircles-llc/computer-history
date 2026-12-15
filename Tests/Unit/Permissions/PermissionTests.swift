import AppKit
import Testing
import UserNotifications
@testable import App

/// The permissions the app asks for: how they are named, how a change is noticed, and
/// the pane in Settings that shows them. Images go to the preview folder when one is
/// given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1)), .endsInTime) struct PermissionTests {
    @Test(.timeLimit(.minutes(1))) func launchDoesNotWaitForeverForOnePermission() async throws {
        let clock = TestClock()
        let held = TestSuspension()
        defer { held.release() }
        var reads = 0
        var system = PermissionSystem.test { _ in true }
        system.state = { permission in
            if permission == .notifications {
                reads += 1
                await held.suspendOnce()
            }
            return .allowed
        }
        let launch = Task {
            await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: clock, limit: .seconds(1))
        }
        try await held.waitForArrival(during: launch)
        await clock.advance(by: .seconds(1))
        let monitor = await launch.value
        #expect(monitor.state(of: .notifications) == .unknown)
        #expect(!monitor.missing.contains(.notifications))
        #expect(Permission.notifications.steps(in: .unknown).isEmpty)
        for _ in 0..<5 {
            monitor.checkIfIdle()
            await monitor.settle()
        }
        #expect(reads == 1)
        #expect(monitor.isGranted(.screenRecording))
        held.release()
    }

    @Test(.timeLimit(.minutes(1))) func aStalledCheckCannotActOnAStaleGrant() async throws {
        let clock = TestClock()
        let held = TestSuspension()
        defer { held.release() }
        let finished = AsyncStream<Void>.makeStream()
        var calls = 0
        var actions = 0
        var system = PermissionSystem.test { _ in true }
        system.state = { permission in
            guard permission == .microphone else { return .allowed }
            calls += 1
            if calls == 2 {
                await held.suspendOnce()
            }
            if calls == 3 { finished.continuation.yield() }
            return calls > 2 ? .refused : .allowed
        }
        system.ask = { _ in actions += 1 }
        system.openSettings = { _ in actions += 1 }
        let monitor = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: clock, limit: .seconds(1))
        let click = monitor.check(permissions: [.microphone]) { actions += 1 }
        try await held.waitForArrival(during: click)
        await clock.advance(by: .seconds(1))
        await click.value
        #expect(monitor.isGranted(.microphone))
        #expect(monitor.isChecking(.microphone))
        await monitor.allow(.microphone)
        _ = await monitor.ask(.microphone)
        #expect(calls == 2 && actions == 0)
        held.release()
        var iterator = finished.stream.makeAsyncIterator()
        _ = await iterator.next()
        await monitor.settle()
        #expect(calls == 3 && actions == 0)
        #expect(!monitor.isChecking(.microphone))
        #expect(monitor.state(of: .microphone) == .refused)
    }

    @Test(.timeLimit(.minutes(1))) func aClickDoesNotReuseAnAnswerTakenBeforeIt() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let decisions = TestPermissions()
        var system = PermissionSystem.test { _ in true }
        system.state = { permission in
            guard permission == .microphone else { return .allowed }
            let answer = decisions[permission]
            if answer == .notDecided { await held.suspendOnce() }
            return answer
        }
        let monitor = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: TestClock())
        decisions[.microphone] = .notDecided
        let check = monitor.check(.microphone)
        try await held.waitForArrival(during: check)
        decisions[.microphone] = .refused
        var clicked: PermissionState?
        let click = monitor.check(permissions: [.microphone]) { clicked = monitor.state(of: .microphone) }
        held.release()
        await click.value
        await check.value
        #expect(clicked == .refused)
        #expect(monitor.state(of: .microphone) == .refused)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentAsksShareTheSameAnswer() async throws {
        let held = TestSuspension()
        defer { held.release() }
        var system = PermissionSystem.test { _ in true }
        var state = PermissionState.notDecided
        var asked: [Permission] = []
        system.state = { $0 == .notifications ? state : .allowed }
        system.ask = {
            asked.append($0)
            await held.suspendOnce()
            state = .allowed
        }
        let monitor = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: TestClock())
        let first = Task { await monitor.ask(.notifications) }
        try await held.waitForArrival(during: first)
        let joined = AsyncStream<Void>.makeStream()
        let second = Task {
            joined.continuation.yield(())
            return await monitor.ask(.notifications)
        }
        var arrivals = joined.stream.makeAsyncIterator()
        _ = await arrivals.next()
        held.release()
        #expect(await first.value == .allowed)
        #expect(await second.value == .allowed)
        #expect(asked == [.notifications])
    }

    @Test(.timeLimit(.minutes(1))) func aRequestWaitsForAFreshReadingWhileTheMainActorRemainsFree() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let decisions = TestPermissions()
        decisions[.notifications] = .notDecided
        var requests = 0
        var system = PermissionSystem.test { _ in true }
        system.state = { permission in
            guard permission == .notifications else { return .allowed }
            if decisions[permission] == .refused { await held.suspendOnce() }
            return decisions[permission]
        }
        system.ask = { _ in requests += 1 }
        let monitor = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: TestClock())
        decisions[.notifications] = .refused
        let answer = Task { await monitor.ask(.notifications) }
        try await held.waitForArrival(during: answer)
        #expect(monitor.state(of: .notifications) == .notDecided && requests == 0)
        held.release()
        #expect(await answer.value == .refused)
        #expect(requests == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aSourceStoppedDuringAPreflightDoesNotAsk() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let decisions = TestPermissions()
        var requests = 0
        var system = PermissionSystem.test { _ in true }
        system.state = { permission in
            if decisions[permission] == .notDecided { await held.suspendOnce() }
            return decisions[permission]
        }
        system.ask = { _ in requests += 1 }
        let monitor = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: TestClock())
        decisions[.microphone] = .notDecided
        let answer = Task { await monitor.ask(.microphone) }
        try await held.waitForArrival(during: answer)
        answer.cancel()
        held.release()
        #expect(await answer.value == .notDecided)
        #expect(requests == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aSlowCheckNeitherQueuesTicksNorOverwritesANewerChoice() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let decisions = TestPermissions()
        var notificationsRead = 0
        var system = PermissionSystem.test { _ in true }
        system.state = { permission in
            if permission == .notifications {
                notificationsRead += 1
                if notificationsRead == 2 { await held.suspendOnce() }
            }
            return decisions[permission]
        }
        let monitor = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: TestClock())
        let slow = monitor.check()
        try await held.waitForArrival(during: slow)
        for _ in 0..<20 { monitor.checkIfIdle() }
        decisions[.accessibility] = .refused
        await monitor.check(.accessibility).value
        #expect(!monitor.isGranted(.accessibility))
        held.release()
        await monitor.settle()
        #expect(!monitor.isGranted(.accessibility))
        #expect(notificationsRead == 2)
    }

    @Test func theNamesAreThoseSystemSettingsShows() {
        // Every name is found in the system's bundles; none is a key given back for want of it.
        let names = Permission.allCases.compactMap(\.settingsName)
        #expect(names.count == Permission.allCases.count && names.allSatisfy { !$0.isEmpty })
        #expect(Set(names).isDisjoint(with: Permission.allCases.map { SystemSettingsNames.source(of: $0).key }))
        #expect(SystemSettingsNames.privacyAndSecurity != nil)
        // A pane whose table has no English takes its name from its Info.plist.
        #expect(SystemSettingsNames.storage != nil)
        #expect(Permission.allCases.allSatisfy { $0.settingsPlace == $0.settingsName })
        // The rename of macOS 27.3, on a Mac that has it, in System Settings' English
        // whatever the Mac's language is.
        if ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)) {
            let english = SystemSettingsNames.names(in: "en")
            let lists: [Permission: String] = [
                .accessibility: "System & App Protection Override", .screenRecording: "Screen & System Audio Recording",
                .microphone: "Microphone", .systemAudio: "System Audio Recording Only", .fullDiskAccess: "Full Disk Access",
                .contacts: "Contacts", .notifications: "Notifications",
            ]
            #expect(lists.count == Permission.allCases.count)
            for (permission, name) in lists { #expect(english.lists[permission] == name) }
            #expect(english.privacyAndSecurity == "Privacy & Security")
            #expect(english.systemSettings == "System Settings")
            #expect(english.storage == "Storage")
        }
    }

    /// The names are those of the language System Settings shows itself in, which may not
    /// be the app's: the row the app presses for Full Disk Access is found by them.
    @Test func theNamesAreInSystemSettingsLanguage() throws {
        #expect(SystemSettingsNames.language(for: ["de-CH", "en"]) == "de")
        #expect(SystemSettingsNames.language(for: ["he-IL"]) == "he")
        // A language System Settings lacks gives way to the user's next.
        #expect(SystemSettingsNames.language(for: ["ga", "fr-CA", "en"]) == "fr_CA")
        let english = SystemSettingsNames.names(in: "en"), german = SystemSettingsNames.names(in: "de"), hebrew = SystemSettingsNames.names(in: "he")
        for permission in Permission.allCases {
            let source = SystemSettingsNames.source(of: permission)
            #expect(german.lists[permission] == SystemString.lookUp(source, language: "de"))
            #expect(hebrew.lists[permission] == SystemString.lookUp(source, language: "he"))
        }
        #expect(german.lists[.fullDiskAccess] != english.lists[.fullDiskAccess])
        #expect(hebrew.privacyAndSecurity != english.privacyAndSecurity)
        #expect(german.systemSettings != english.systemSettings)
        // What the app shows and presses is in System Settings' language now.
        let now = SystemSettingsNames.names(in: SystemSettingsNames.language(for: SystemSettingsNames.settingsLanguages))
        #expect(Permission.fullDiskAccess.settingsName == now.lists[.fullDiskAccess] ?? nil)
        #expect(SystemSettingsNames.systemSettings == now.systemSettings)
    }

    @Test(.timeLimit(.minutes(1))) func anUnansweredCheckIsNotLoggedAsARefusal() async {
        let activity = await PermissionStateSource { _ in .unknown }.read()
        let sound = SoundStateSource.readings(for: SoundCaptureStatus(isOn: true, microphonePermission: .unknown, systemSoundPermission: .unknown))
        let readings = activity + sound
        #expect(Set(readings.compactMap(\.identifier)) == Set(Permission.allCases.filter(\.isForRecording).map(\.identifier)))
        #expect(readings.allSatisfy { $0.kind == SpanRecord.unavailableKind && $0.value == "{}" })
    }

    @Test(.timeLimit(.minutes(1))) func theLogNamesWhatIsMissing() async {
        let missing = Set(await PermissionStateSource { $0 == .screenRecording ? .allowed : .refused }.read().map(\.identifier))
        // The permissions for sound are the sound source's to report, with its reasons.
        #expect(missing == [Permission.accessibility.identifier])
        #expect(Permission.screenRecording.identifier == "screen" && Permission.accessibility.identifier == "accessibility")
    }

    @Test(.timeLimit(.minutes(1))) func aChangeIsAnnouncedOnce() async {
        var granted: Set<Permission> = [.screenRecording, .microphone, .systemAudio, .fullDiskAccess, .contacts, .notifications]
        let monitor = await PermissionMonitor(system: .test { granted.contains($0) }, workspace: NotificationCenter(), clock: TestClock())
        #expect(monitor.missing == [.accessibility])
        @MainActor final class Count { var value = 0 }
        let count = Count()
        var announcements: Int { count.value }
        // Posted on the main thread, where the monitor runs.
        let observer = NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: monitor, queue: nil) { _ in
            MainActor.assumeIsolated { count.value += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await monitor.check().value
        #expect(announcements == 0)
        granted.insert(.accessibility)
        await monitor.check().value
        await monitor.check().value
        #expect(announcements == 1)
        #expect(monitor.missing.isEmpty)
        granted = []
        await monitor.check().value
        #expect(announcements == 2)
        #expect(monitor.missing == Set(Permission.allCases))
    }

    /// Asking costs the system's permission service time, so only the monitor asks, when the
    /// answer can have changed, and the rest of the app reads what it last heard.
    @Test(.timeLimit(.minutes(1))) func theSystemIsAskedOnlyByTheMonitorAndOftenOnlyWhileSystemSettingsRun() async throws {
        var askCount = 0
        var areSettingsOpen = false
        var granted = Set(Permission.allCases)
        var system = PermissionSystem.test { granted.contains($0) }
        let state = system.state
        system.state = {
            askCount += 1
            return await state($0)
        }
        system.isSettingsOpen = { areSettingsOpen }
        let workspace = NotificationCenter()
        let clock = TestClock()
        let monitor = await PermissionMonitor(system: system, workspace: workspace, clock: clock)
        /// Moves the time on to the next tick and waits for what it asks.
        func tick(after duration: Duration, asks count: Int) async throws {
            // What sleeps is not waited for here, and nothing is due before the last second.
            clock.advance(to: clock.now.advanced(by: duration - .seconds(1)))
            await clock.advance(by: .seconds(1))
            try await wait(until: "the tick has asked about every permission") { askCount >= count }
            await monitor.settle()
        }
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
        await monitor.settle()
        #expect(askCount == 2 * Permission.allCases.count)
        #expect(monitor.checkInterval == PermissionMonitor.intervalWhileSettingsAreOpen)
        #expect(monitor.missing == [.accessibility] && states.isGranted(.accessibility) == false)
        // Every two seconds while it runs, counted from when it launched.
        try await tick(after: .seconds(2), asks: 3 * Permission.allCases.count)
        try await tick(after: .seconds(2), asks: 4 * Permission.allCases.count)
        #expect(askCount == 4 * Permission.allCases.count)

        // It quits: what was changed last is asked about, and the timer slows again.
        granted.insert(.accessibility)
        areSettingsOpen = false
        workspace.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        await monitor.settle()
        #expect(monitor.missing.isEmpty)
        #expect(monitor.checkInterval == PermissionMonitor.interval)
        #expect(askCount == 5 * Permission.allCases.count)
        // From then on once a minute.
        try await tick(after: .seconds(60), asks: 6 * Permission.allCases.count)
        #expect(askCount == 6 * Permission.allCases.count)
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

    /// Full Disk Access is given in a list of its own, which its link names, and the alert
    /// says the steps from the page the link opens to the app's switch in that list.
    @Test func fullDiskAccessIsAllowedInItsOwnList() throws {
        #expect(Permission.fullDiskAccess.settingsURL.absoluteString == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")
        // Every other permission opens a list of its own.
        #expect(Set(Permission.allCases.map(\.settingsURL)).count == Permission.allCases.count)
        let pane = try #require(SystemSettingsNames.privacyAndSecurity)
        let name = try #require(Permission.fullDiskAccess.settingsName)
        #expect(Permission.fullDiskAccessSteps == "In \(pane), click \(name), then turn on \(LocalizedText.appName). If it isn’t in the list, click the Add button (+) below the list to add it.")
        // The steps are the alert's, not the row's: no permission's row says how to give it.
        #expect(Permission.allCases.allSatisfy { $0.advice(in: .refused) == nil && $0.advice(in: .notDecided) == nil })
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
        #expect(Permission.notifications.advice(in: .limited) == "Notifications aren’t shown on the desktop.")
        #expect(Permission.allCases.filter { $0.advice(in: .limited) != nil } == [.notifications])
        #expect(Permission.notifications.advice(in: .allowed) == nil && Permission.notifications.advice(in: .refused) == nil)
    }

    /// The monitor counts notifications that are delivered without being shown as given,
    /// the menu and the icon say nothing of notifications, and Settings says both.
    @Test(.timeLimit(.minutes(1))) func notificationsMissingOrNotShownAreSaidInSettingsOnly() async throws {
        @MainActor final class Record { var asked: [Permission] = []; var opened: [Permission] = [] }
        let record = Record()
        let decisions = TestPermissions()
        decisions[.notifications] = .notDecided
        var system = SystemSources.test()
        system.permissions.state = { decisions[$0] }
        system.permissions.ask = { record.asked.append($0) }
        system.permissions.openSettings = { record.opened.append($0) }
        let directory = TemporaryFolder.current.appending(path: "PermissionTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PermissionTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let controller = StatusItemController(services: services, statusBar: nil)
        // The row is in General, under the reminder, which is what it is for.
        let place = SettingsCatalog.destination(of: .notifications)
        #expect(place.page == .general)
        let (pane, window) = settingsPane(place.page, services: services)
        defer { window.close() }
        let row = try #require(pane.rowView(place.row ?? ""))
        let button = try #require(row.actionButtons.first)

        // Not decided: missing, said in Settings, where the button shows the system's request.
        pane.viewWillAppear()
        #expect(services.permissions.missing == [.notifications])
        #expect(!controller.menu.items.contains { $0.title.hasPrefix("Allow") } && !controller.icon.needsAttention)
        #expect(row.valueText == "Not Asked" && button.title == "Allow…" && !button.isHidden)
        #expect(row.noteText == Permission.notifications.purpose)
        button.sendAction(button.action, to: button.target)
        try await wait(until: "the request has been made") { !record.asked.isEmpty }
        #expect(record.asked == [.notifications] && record.opened.isEmpty)

        // Allowed but not shown: given, and the row says what the user does not see.
        decisions[.notifications] = .limited
        await services.permissions.check().value
        #expect(services.permissions.missing.isEmpty && services.permissions.isGranted(.notifications))
        // Its button opens the app's page in Notifications, where they are shown.
        #expect(row.valueText == "Allowed" && !button.isHidden && button.title == "Options…")
        #expect(row.noteText == [Permission.notifications.purpose, try #require(Permission.notifications.advice(in: .limited))].joined(separator: " "))

        // Turned off: the button opens the app's page in Notifications.
        decisions[.notifications] = .refused
        await services.permissions.check().value
        #expect(row.valueText == "Not Allowed" && !button.isHidden && row.noteText == Permission.notifications.purpose)
        #expect(!controller.menu.items.contains { $0.title.hasPrefix("Allow") } && !controller.icon.needsAttention)
        button.sendAction(button.action, to: button.target)
        try await wait(until: "the list in System Settings has been opened") { !record.opened.isEmpty }
        #expect(record.opened == [.notifications] && record.asked == [.notifications])
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            decisions[.notifications] = .limited
            await services.permissions.check().value
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-permissions-notifications-not-shown-\(appearanceName)")
        }
    }

    /// The system's notification centre answers, off the main thread, without a request.
    @Test(.liveSystem, .timeLimit(.minutes(1))) func theNotificationCentreAnswers() async {
        let start = ContinuousClock.now
        let state = await Permission.notifications.readState()
        let first = start.duration(to: .now)
        let again = ContinuousClock.now
        for _ in 0..<20 { _ = await Permission.notifications.readState() }
        let later = again.duration(to: .now) / 20
        print("Notifications: \(state), first read \(first), later reads \(later) each")
    }

    /// Each permission's row says what it gives in one sentence, or two for the one that
    /// reads what macOS keeps, and the pane has one button to where they are taken away.
    @Test func eachRowSaysWhatThePermissionGivesInShort() {
        for permission in Permission.allCases {
            #expect(permission.purpose.count <= 160 && permission.purpose.split(separator: ". ").count <= 2, "\(permission)")
        }
        #expect(Permission.systemAudio.purpose == "Records the sound your Mac plays while audio recording is on.")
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
        let monitor = await PermissionMonitor(system: system, workspace: NotificationCenter(), clock: TestClock())

        // The monitor last heard "allowed"; the microphone has since been reset to not decided.
        states[.microphone] = .notDecided
        await monitor.allow(.microphone)
        #expect(record.asked == [.microphone] && record.opened.isEmpty)
        #expect(monitor.state(of: .microphone) == .allowed)

        // Turned off: the system asks no more, so the list is opened.
        states[.screenRecording] = .refused
        await monitor.allow(.screenRecording)
        #expect(record.opened == [.screenRecording] && record.asked == [.microphone])

        // Allowed: the list is where it is taken away.
        await monitor.allow(.contacts)
        #expect(record.opened == [.screenRecording, .contacts])

        // Full Disk Access is never asked for.
        states[.fullDiskAccess] = .notDecided
        await monitor.allow(.fullDiskAccess)
        #expect(record.opened.last == .fullDiskAccess && !record.asked.contains(.fullDiskAccess))

        // What asks on its own asks only while the user has not decided.
        states[.contacts] = .refused
        await monitor.check().value
        #expect(await monitor.ask(.contacts) == .refused)
        states[.systemAudio] = .notDecided
        await monitor.check().value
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
        let requests = AsyncStream<Permission>.makeStream()
        defer { requests.continuation.finish() }
        var asked = requests.stream.makeAsyncIterator()
        system.permissions.ask = {
            record.asked.append($0)
            requests.continuation.yield($0)
        }
        let directory = TemporaryFolder.current.appending(path: "PermissionTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PermissionTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let controller = StatusItemController(services: services, statusBar: nil)
        let missing = { controller.sourceStatuses[.audio]?.missing ?? [] }

        // Audio is off, as at a first launch.
        #expect(!preferences.audioRecording.isOn)
        services.audio.synchronize()
        // Turning sound off retires the inputs and publishes the status synchronously.
        #expect(!services.audio.status.isOn)
        #expect(record.asked.isEmpty)
        #expect(missing().isEmpty)
        #expect(!controller.icon.needsAttention)

        // The Audio page lists both as they are, and its button shows the system's request.
        let (pane, window) = settingsPane(.audio, services: services)
        defer { window.close() }
        pane.viewWillAppear()
        let rows = try [Permission.microphone, .systemAudio].map { try #require(pane.rowView(SettingsCatalog.destination(of: $0).row ?? "")) }
        #expect(rows.map(\.valueText) == ["Not Asked", "Not Asked"])
        let microphone = try #require(rows[0].actionButtons.first)
        try #require(!microphone.isHidden)
        try #require(microphone.sendAction(microphone.action, to: microphone.target))
        #expect(await asked.next() == .microphone)
        await services.permissions.settle()
        #expect(record.asked == [.microphone])
        #expect(missing().isEmpty && !controller.icon.needsAttention)

        // Audio on: the microphone is asked for, and what is missing is said.
        record.asked = []
        preferences.audioRecording = .on
        #expect(await asked.next() == .microphone)
        await services.permissions.settle()
        #expect(record.asked == [.microphone])
        #expect(missing() == [.systemAudio, .microphone])
        #expect(controller.icon.needsAttention)

        // Audio off again: nothing is said to be missing.
        preferences.audioRecording = .off
        #expect(!services.audio.status.isOn)
        #expect(missing().isEmpty && !controller.icon.needsAttention)
        await services.audio.stop()
    }

    /// The permission service tells the states apart as System Settings shows them.
    @Test(.liveSystem) func thePermissionServiceAnswers() {
        for permission: Permission in [.screenRecording, .accessibility, .systemAudio] {
            #expect(PermissionService.preflight(permission) != nil)
        }
        #expect(PermissionService.preflight(.microphone) == nil)
    }

    /// Each permission's row is on the page of what needs it, and says whether it is allowed.
    @Test(.timeLimit(.minutes(1))) func eachPageSaysWhatIsAllowed() async throws {
        let directory = TemporaryFolder.current.appending(path: "PermissionTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PermissionTests-\(UUID().uuidString)")))
        let granted = Set<Permission>([.accessibility, .systemAudio, .fullDiskAccess, .contacts, .notifications])
        let services = await AppServices(
            preferences: preferences, library: library, seeds: try await library.identifierSeeds(),
            system: .test { granted.contains($0) }
        )
        for permission in Permission.allCases {
            let place = SettingsCatalog.destination(of: permission)
            let (pane, window) = settingsPane(place.page, services: services)
            defer { window.close() }
            pane.viewWillAppear()
            let row = try #require(pane.rowView(place.row ?? ""), "\(permission)")
            #expect(row.valueText == (granted.contains(permission) ? "Allowed" : "Not Allowed"), "\(permission)")
        }
    }
}
