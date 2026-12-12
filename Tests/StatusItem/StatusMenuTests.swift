import AppKit
import Testing
@testable import App

/// The menu bar menu, made before it is opened: the header with the switch for recording and
/// its status line, and a row for each source of recording. Images of the header
/// go to the preview folder when one is given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder) struct StatusMenuTests {
    private func services(
        granted: @escaping (Permission) -> Bool = { _ in true }, microphones: @escaping () -> MicrophoneChoice.Choice = { .record([]) }
    ) async throws -> (AppServices, Preferences) {
        let directory = TemporaryFolder.current.appending(path: "StatusMenuTests-\(UUID().uuidString)")
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "StatusMenuTests-\(UUID().uuidString)")))
        var system = SystemSources.test(isGranted: granted)
        system.sound.microphoneChoice = { _ in microphones() }
        let services = await AppServices(
            preferences: preferences,
            library: try Library(location: LibraryLocation(directory: directory)), seeds: IdentifierSeeds(chunk: 1, frame: 1),
            system: system
        )
        return (services, preferences)
    }

    /// A click on a row as the menu gives it: a press and a release at the row's centre.
    private func click(_ view: NSView) {
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )!
            type == .leftMouseDown ? view.mouseDown(with: event) : view.mouseUp(with: event)
        }
    }

    /// Whether the menu holds the same items, the same objects, as `items`.
    private func holds(_ menu: NSMenu, _ items: [NSMenuItem]) -> Bool {
        menu.items.count == items.count && zip(menu.items, items).allSatisfy { $0 === $1 }
    }

    /// A key as the menu gives it to the selected row.
    private func press(_ characters: String, on view: NSView) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0
        )!
        view.keyDown(with: event)
    }

    @Test func theMenuIsReadyBeforeItOpensAndFollowsPermissions() async throws {
        var granted = Set(Permission.allCases)
        let (services, preferences) = try await services(granted: { granted.contains($0) })
        let controller = StatusItemController(services: services, statusBar: nil)
        let titles = { controller.menu.items.map(\.title) }
        // The header and a separator, then the sources in the order of Settings' panes.
        #expect(Array(titles().prefix(10)) == [
            LocalizedText.appName, "", "Screen", "Window Text", "Audio Recording", "Typed Text", "Clipboard", "Now Playing", "Other Devices", "",
        ])
        #expect(controller.menu.items[0].view === controller.header)
        #expect(controller.menu.items[1].isSeparatorItem)
        #expect(controller.menu.items[4].view === controller.sourceRows[.audio]!)
        #expect(controller.menu.items[9].isSeparatorItem)
        #expect(titles().contains("Search \(LocalizedText.appName)…"))
        #expect(titles().last == "Quit")

        // An update that changes nothing leaves every item as it is, so that an open menu keeps
        // its selection.
        let before = controller.menu.items
        await services.permissions.check().value
        #expect(holds(controller.menu, before))

        // A missing permission is said by the sources that need it, which show the circle of a
        // source that is not recorded; no item of its own is put in the menu.
        granted.remove(.accessibility)
        await services.permissions.check().value
        #expect(holds(controller.menu, before))
        let windowText = try #require(controller.sourceRows[.recorded(.windowText)])
        #expect(windowText.subtitle == "Needs Permission" && !windowText.isRecording && windowText.isOn && windowText.isEnabled)
        #expect(controller.sourceRows[.recorded(.typedText)]?.subtitle == "Needs Permission")
        // Choosing the row asks for the permission. Refused before, it is more than the
        // system's request: Settings opens at the source's page, pointing at the permission's
        // row. The source stays on.
        var opened: [SettingsDestination?] = []
        controller.onOpenSettings = { opened.append($0) }
        click(windowText)
        await services.permissions.settle()
        #expect(opened == [SettingsDestination(.appsAndWindows, row: "appsAndWindows.permissions.\(Permission.accessibility.rawValue)")])
        #expect(preferences.records(.windowText))
        // The same permission for Typed Text points at its own page's row.
        click(try #require(controller.sourceRows[.recorded(.typedText)]))
        await services.permissions.settle()
        #expect(opened.last == SettingsDestination(.keyboardAndClicks, row: "keyboardAndClicks.permissions.\(Permission.accessibility.rawValue)"))
        // Audio missing both of its permissions points at both rows.
        #expect(SettingsCatalog.destination(of: [.systemAudio, .microphone], on: .audio) == SettingsDestination(
            .audio, rows: ["audio.permissions.\(Permission.systemAudio.rawValue)", "audio.permissions.\(Permission.microphone.rawValue)"]
        ))
        // Sound is not on, so its permissions are not said.
        granted.remove(.microphone)
        await services.permissions.check().value
        #expect(controller.sourceRows[.audio]?.subtitle == "Off")
    }

    @Test func choosingASourceUsesThePermissionAtTheClick() async throws {
        let states = TestPermissions()
        let (services, preferences) = try await services(granted: { states[$0].isGranted })
        let controller = StatusItemController(services: services, statusBar: nil)
        let row = try #require(controller.sourceRows[.recorded(.windowText)])
        var opened: SettingsDestination?
        controller.onOpenSettings = { opened = $0 }
        states[.accessibility] = .refused
        click(row)
        await services.permissions.settle()
        #expect(opened == SettingsDestination(.appsAndWindows, row: "appsAndWindows.permissions.accessibility"))
        #expect(preferences.records(.windowText))
        states[.accessibility] = .allowed
        click(row)
        await services.permissions.settle()
        #expect(!preferences.records(.windowText))
    }

    /// A state of the recorders.
    private static func recording(
        _ screen: CaptureController.State, isRecordingEnabled: Bool = true, isLogging: Bool = true, macSound: Bool = false, microphone: Bool = false,
        microphonePermission: PermissionState = .allowed, systemSoundPermission: PermissionState? = nil, microphonesLeftOut: Bool = false,
        displaysAreAsleep: Bool = false
    ) -> RecordingState {
        RecordingState(
            isRecordingEnabled: isRecordingEnabled, screen: screen,
            sound: SoundCaptureStatus(
                isOn: macSound || microphone || systemSoundPermission != nil,
                microphones: microphone ? [MicrophoneDevice(id: 1, uid: "built-in", name: "Microphone", transport: "bltn")] : [],
                microphonesLeftOutSince: microphonesLeftOut ? .distantPast : nil,
                microphonePermission: microphonePermission, systemSoundPermission: systemSoundPermission ?? (macSound ? .allowed : .refused)
            ),
            isLogging: isLogging, displaysAreAsleep: displaysAreAsleep
        )
    }

    /// The status line says whether the app records, or is paused; why a source is not
    /// recorded is said under the source.
    @Test func theStatusLineSaysTheStateAsItIs() {
        let states: [CaptureController.State] = [.capturing, .displaysAsleep, .turnedOff, .needsPermission, .couldNotStart, .couldNotSave(nil), .couldNotSave(.diskFull)]
        for state in states {
            // The log records whatever the screen does.
            #expect(StatusItemController.statusLine(Self.recording(state)) == "Recording")
            // With the switch off recording is paused, whatever else holds, also while capture
            // is still stopping.
            #expect(StatusItemController.statusLine(Self.recording(state, isRecordingEnabled: false, isLogging: false)) == "Recording Paused")
        }
        #expect(StatusItemController.statusLine(Self.recording(.paused, isLogging: false)) == "Not Recording")
        #expect(StatusItemController.statusLine(Self.recording(.needsPermission, isLogging: false)) == "Not Recording")
        #expect(StatusItemController.statusLine(Self.recording(.needsPermission, isLogging: false, macSound: true)) == "Recording")
    }

    /// Each source's row says its own state: off, paused with recording, not allowed or not
    /// available, why the screen is not recorded, or on. Only a source recorded now has the
    /// filled circle: one that is on but kept from recording shows the circle of one that is
    /// off. A source kept by a permission names the permission to ask for.
    @Test func eachSourceSaysItsOwnState() {
        func subtitle(_ source: RecordingSwitch, isOn: Bool = true, _ recording: RecordingState = Self.recording(.capturing), refused: Set<Permission> = [], canReadNowPlaying: Bool = true) -> String {
            let status = StatusItemController.status(of: source, isOn: isOn, recording: recording, isAllowed: { !refused.contains($0) }, canReadNowPlaying: canReadNowPlaying)
            #expect(status.isRecording == (status.text == "On"))
            let needed: [RecordingSwitch: Permission] = [.screen: .screenRecording, .windowText: .accessibility, .typedText: .accessibility, .reportedActivity: .fullDiskAccess]
            #expect(status.missing == (status.text == "Needs Permission" ? [needed[source]!] : []))
            return status.text
        }
        let paused = Self.recording(.paused, isRecordingEnabled: false, isLogging: false)
        for source in RecordingSwitch.allCases {
            #expect(subtitle(source) == "On")
            #expect(subtitle(source, isOn: false) == "Off")
            #expect(subtitle(source, isOn: false, paused) == "Off")
            #expect(subtitle(source, paused) == "Recording Paused")
        }
        let screen: [(CaptureController.State, String)] = [
            (.paused, "Not Recording"), (.turnedOff, "Not Recording"), (.displaysAsleep, "Displays Asleep"), (.needsPermission, "Needs Permission"), (.couldNotStart, "Can’t Record the Screen"),
            (.couldNotSave(nil), "Can’t Save Recordings"), (.couldNotSave(.diskFull), "Not Enough Storage"),
        ]
        for (state, line) in screen { #expect(subtitle(.screen, Self.recording(state)) == line) }
        // Without Accessibility neither window text nor typed text is recorded; the clipboard is.
        #expect(subtitle(.windowText, refused: [.accessibility]) == "Needs Permission")
        #expect(subtitle(.typedText, refused: [.accessibility]) == "Needs Permission")
        #expect(subtitle(.clipboard, refused: [.accessibility]) == "On")
        #expect(subtitle(.reportedActivity, refused: [.fullDiskAccess]) == "Needs Permission")
        #expect(subtitle(.reportedActivity, paused, refused: [.fullDiskAccess]) == "Recording Paused")
        #expect(subtitle(.nowPlaying, canReadNowPlaying: false) == "Not Available")
        // On, but the log is not running yet, or failed to start.
        #expect(subtitle(.clipboard, Self.recording(.capturing, isLogging: false)) == "Not Recording")
        // Window text is read from the screen, and not while every display sleeps; typed text is.
        #expect(subtitle(.windowText, Self.recording(.displaysAsleep, displaysAreAsleep: true)) == "Displays Asleep")
        #expect(subtitle(.typedText, Self.recording(.displaysAsleep, displaysAreAsleep: true)) == "On")
    }

    /// A source's row and its switch in Settings are one setting: turning either turns the
    /// other, and the row is dimmed with the rest of this Mac's sources while recording is off.
    @Test func eachSourcesRowIsItsSettingsSwitch() async throws {
        let (services, preferences) = try await services()
        let controller = StatusItemController(services: services, statusBar: nil)
        let catalog = SettingsCatalog(services: services)
        let items = controller.menu.items
        let switches: [RecordingSwitch: String] = [
            .screen: "screen.records", .windowText: "appsAndWindows.windowText", .typedText: "keyboardAndClicks.typedText", .clipboard: "clipboard.records",
            .nowPlaying: "nowPlaying.records", .reportedActivity: "otherDevices.import",
        ]
        for (source, id) in switches {
            let row = try #require(controller.sourceRows[.recorded(source)])
            let declared = try #require(catalog.pages.lazy.flatMap(\.groups).flatMap(\.content.declaredRows).first { $0.id == id })
            guard case .toggle(let isOn, let set) = declared.control else {
                Issue.record("\(id) is not a switch")
                continue
            }
            #expect(row.isOn && isOn())
            #expect(row.accessibilityLabel() == source.name)
            // The row turns the setting, and Settings' switch reads it.
            click(row)
            await services.permissions.settle()
            #expect(!preferences.records(source) && !row.isOn && !isOn())
            #expect(row.accessibilityHelp() == "Off")
            // Settings' switch turns it, and the row follows.
            set(true, NSView())
            #expect(preferences.records(source) && row.isOn)
            // Return, Space and the item's own action turn it too.
            press("\r", on: row)
            await services.permissions.settle()
            #expect(!preferences.records(source))
            press(" ", on: row)
            await services.permissions.settle()
            #expect(preferences.records(source))
            let index = try #require(controller.menu.items.firstIndex { $0.view === row })
            controller.menu.performActionForItem(at: index)
            await services.permissions.settle()
            #expect(!preferences.records(source) && !row.isOn)
            preferences.setRecords(source, true)
            #expect(row.isOn)
        }
        // Recording off: every source is dimmed and keeps its choice, the other devices too.
        preferences.isRecordingEnabled = false
        for source in StatusItemController.Source.all {
            let row = try #require(controller.sourceRows[source])
            #expect(!row.isEnabled && !row.isRecording)
            #expect(row.isOn == (source != .audio))
            #expect(row.subtitle == (source == .audio ? "Off" : "Recording Paused"))
        }
        let otherDevices = try #require(controller.sourceRows[.recorded(.reportedActivity)])
        click(otherDevices)
        await services.permissions.settle()
        #expect(preferences.records(.reportedActivity))
        // Nothing was taken out of the menu or put in: the rows changed in place.
        #expect(holds(controller.menu, items))
    }

    /// Each failure of the screen's recording says what it is; only a full disk has a place
    /// to put it right.
    @Test func eachFailureSaysWhatItIs() {
        #expect(StatusItemController.failureSentence(.couldNotStart) == "The screen can’t be recorded right now. Recording is tried again every 30 seconds.")
        #expect(StatusItemController.failureSentence(.couldNotSave(nil)) == "What is recorded can’t be saved.")
        #expect(StatusItemController.failureSentence(.couldNotSave(.diskFull)) == "There isn’t enough storage to save what is recorded. Recording continues once space is freed.")
        #expect(StatusItemController.failureSentence(.capturing) == nil)
        #expect(StatusItemController.offersStorage(Self.recording(.couldNotSave(.diskFull))))
        #expect(!StatusItemController.offersStorage(Self.recording(.couldNotSave(.damaged))))
        #expect(!StatusItemController.offersStorage(Self.recording(.couldNotStart)))
        #expect(!StatusItemController.offersStorage(Self.recording(.couldNotSave(.diskFull), isRecordingEnabled: false)))
    }

    /// Audio's subtitle names only the sources of sound recorded now, and a microphone the Mac
    /// does not have; its circle is filled while either source is recorded.
    @Test func audiosSubtitleNamesWhatIsRecorded() {
        func subtitle(_ audio: AudioRecording, _ recording: RecordingState) -> String {
            let status = StatusItemController.audioStatus(audio, recording: recording)
            #expect(status.isRecording == (audio.isOn && recording.isRecordingEnabled && recording.recordsSound))
            return status.text
        }
        let left = true
        #expect(subtitle(.on, Self.recording(.capturing, macSound: true)) == "Mac, No Microphone")
        #expect(subtitle(.off, Self.recording(.capturing)) == "Off")
        #expect(subtitle(.on, Self.recording(.capturing, macSound: true, microphone: true)) == "Mac and Microphone")
        #expect(subtitle(.on, Self.recording(.capturing, macSound: true, microphonesLeftOut: left)) == "Mac")
        #expect(subtitle(.thisTimeOnly, Self.recording(.capturing, macSound: true, microphone: true)) == "Mac and Microphone, This Time Only")
        #expect(subtitle(.thisTimeOnly, Self.recording(.capturing, macSound: true, microphonesLeftOut: left)) == "Mac, This Time Only")
        #expect(subtitle(.thisTimeOnly, Self.recording(.capturing, microphone: true)) == "Microphone, Needs Permission")
        // Audio on, nothing recorded yet, every permission given.
        var starting = Self.recording(.capturing, systemSoundPermission: .allowed)
        starting.sound.isOn = false
        #expect(subtitle(.on, starting) == "Not Recording")
        // A permission is missing: the row says what is recorded without it, if anything, and
        // asks for it; "Needs Permission" alone means nothing is recorded.
        #expect(subtitle(.on, Self.recording(.capturing, microphonePermission: .refused, systemSoundPermission: .refused)) == "Needs Permission")
        #expect(subtitle(.on, Self.recording(.capturing, macSound: true, microphonePermission: .refused)) == "Mac, Needs Permission")
        #expect(subtitle(.on, Self.recording(.capturing, microphone: true)) == "Microphone, Needs Permission")
        let both = StatusItemController.audioStatus(.on, recording: Self.recording(.capturing, microphonePermission: .notDecided, systemSoundPermission: .refused))
        #expect(both.missing == [.systemAudio, .microphone] && both.text == "Needs Permission")
        #expect(StatusItemController.audioStatus(.on, recording: Self.recording(.capturing, macSound: true, microphonePermission: .refused)).missing == [.microphone])
        #expect(subtitle(.on, Self.recording(.paused, isRecordingEnabled: false, isLogging: false)) == "Recording Paused")
        #expect(subtitle(.off, Self.recording(.paused, isRecordingEnabled: false, isLogging: false)) == "Off")
    }

    /// The icon, the status line, Audio's subtitle and the question before quitting follow
    /// every recorder. Without the Screen Recording permission the log and sound go on, and
    /// nothing says that nothing is recorded; without the microphone, Audio names the Mac
    /// alone; while an excluded app listens, the microphone is not named.
    @Test(.timeLimit(.minutes(1))) func everythingFollowsEveryRecorder() async throws {
        @MainActor final class Microphones { var choice = MicrophoneChoice.Choice.record([]) }
        let microphones = Microphones()
        let device = MicrophoneDevice(id: 1, uid: "built-in", name: "Microphone", transport: "bltn")
        let (services, preferences) = try await services(granted: { $0 != .screenRecording }, microphones: { microphones.choice })
        let controller = StatusItemController(services: services, statusBar: nil)
        let asksBeforeQuitting = { QuitConfirmation.asks(about: nil, while: services.recording) }
        // Nothing has started; the switch is on, so quitting asks.
        #expect(controller.icon.symbolName == "backward.badge.exclamationmark.slash.fill")
        #expect(asksBeforeQuitting())

        // The log records; the screen may not be.
        services.activity.start()
        services.capture.restart(after: .zero)
        while services.capture.state != .needsPermission { try await Task.sleep(for: .milliseconds(10)) }
        await services.activity.settle()
        #expect(controller.icon.symbolName == "backward.badge.exclamationmark.fill")
        #expect(controller.icon.accessibilityDescription == "Recording, needs attention")
        #expect(asksBeforeQuitting())

        // Sound records the Mac and, once it is chosen, the microphone.
        microphones.choice = .record([device])
        preferences.audioRecording = .on
        while !services.recording.recordsMicrophone { await Task.yield() }
        #expect(controller.icon.symbolName == "backward.badge.waveform.badge.exclamationmark.fill")
        #expect(controller.icon.accessibilityDescription == "Recording audio, needs attention")
        #expect(controller.sourceRows[.audio]!.subtitle == "Mac and Microphone")
        // An excluded app listens: the microphone is left out, and not named.
        microphones.choice = .leftOut
        preferences.excludedBundleIDs = ["us.zoom.xos"]
        #expect(!services.recording.recordsMicrophone)
        // Left out on purpose, the microphones are not missing.
        while services.audio.status.microphonesLeftOutSince == nil { await Task.yield() }
        #expect(controller.sourceRows[.audio]!.subtitle == "Mac")

        // The switch off: recording is paused, nothing records, nothing is asked.
        preferences.isRecordingEnabled = false
        while services.recording.recordsSound { await Task.yield() }
        #expect(controller.icon.symbolName == "backward.badge.exclamationmark.slash.fill")
        #expect(controller.header.statusLine == "Recording Paused")
        #expect(!asksBeforeQuitting())
        await services.activity.shutDown()
        await services.capture.shutDown()
    }

    /// The header's switch is the recording setting, and its status line follows capture. The
    /// switch, a click anywhere on the row, and Return or Space turn it, in place.
    @Test(.timeLimit(.minutes(1))) func theHeaderFollowsRecording() async throws {
        let (services, preferences) = try await services { $0 != .screenRecording }
        let controller = StatusItemController(services: services, statusBar: nil)
        let header = controller.header
        let items = controller.menu.items
        #expect(header.toggleSwitch.state == .on)

        // Recording is on but the screen is not allowed, and nothing else records: the line says
        // that nothing records, and Screen says why.
        services.capture.restart(after: .zero)
        while services.capture.state != .needsPermission { try await Task.sleep(for: .milliseconds(10)) }
        #expect(header.statusLine == "Not Recording")
        #expect(controller.sourceRows[.recorded(.screen)]?.subtitle == "Needs Permission")
        #expect(header.toggleSwitch.state == .on)

        // The switch turns recording off, and the line says so at once.
        header.toggleSwitch.performClick(nil)
        #expect(!preferences.isRecordingEnabled)
        #expect(header.toggleSwitch.state == .off)
        #expect(header.statusLine == "Recording Paused")
        #expect(header.toggleSwitch.accessibilityRole() != nil)
        #expect(header.toggleSwitch.accessibilityLabel() == LocalizedText.appName)

        // A click on the row turns it on again, and Return and Space turn it, each once.
        click(header)
        #expect(preferences.isRecordingEnabled)
        #expect(header.toggleSwitch.state == .on)
        press("\r", on: header)
        #expect(!preferences.isRecordingEnabled)
        press(" ", on: header)
        #expect(preferences.isRecordingEnabled)
        // Other keys are the menu's.
        press("a", on: header)
        #expect(preferences.isRecordingEnabled)
        // The item's own action, which accessibility can send, turns it too.
        controller.menu.performActionForItem(at: 0)
        #expect(!preferences.isRecordingEnabled)
        controller.menu.performActionForItem(at: 0)
        #expect(preferences.isRecordingEnabled)
        // Nothing was taken out of the menu or put in: the rows changed in place.
        #expect(holds(controller.menu, items))
        await services.capture.shutDown()

        header.frame.size.width = max(header.frame.width, 260)
        let window = NSWindow(contentRect: header.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = header
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(header, appearance: appearance, name: "status-menu-header-\(name)")
        }
    }

    /// A click on the header outside its switch, Return, Space and accessibility's press each
    /// click the switch itself, so that the switch moves to its new state as it does under the
    /// pointer, and the switch sends the action.
    @Test func theHeaderTurnsItsSwitchAsAClickOnItDoes() throws {
        final class Target: NSObject {
            var senders: [AnyObject?] = []
            @objc func toggle(_ sender: AnyObject?) { senders.append(sender) }
        }
        let target = Target()
        let header = StatusMenuHeaderView(title: "Computer History", target: target, action: #selector(Target.toggle(_:)))
        header.update(isOn: false, status: "Recording Paused")
        #expect(header.toggleSwitch.controlSize == .regular)
        click(header)
        #expect(header.toggleSwitch.state == .on)
        press("\r", on: header)
        #expect(header.toggleSwitch.state == .off)
        press(" ", on: header)
        #expect(header.toggleSwitch.state == .on)
        #expect(header.accessibilityPerformPress())
        #expect(header.toggleSwitch.state == .off)
        #expect(target.senders.count == 4)
        #expect(target.senders.allSatisfy { $0 === header.toggleSwitch })
    }

    /// While the menu is open its items stay the same objects in the same order, whatever is
    /// turned: AppKit's open menu keeps a row for each item it opened with, and logs "rep
    /// returned item view with wrong item" when items are put in or taken out under it. The
    /// header and the sources change in place; the rows under them follow before the menu next
    /// opens, never from its close, where AppKit asks that the menu not be changed.
    @Test func anOpenMenuKeepsItsItems() async throws {
        let (services, preferences) = try await services()
        let controller = StatusItemController(services: services, statusBar: nil)
        let menu = controller.menu
        let openStorage = "Open \(SystemSettingsNames.storage ?? SystemSettingsNames.systemSettings)…"
        controller.menuWillOpen(menu)
        let opened = menu.items
        #expect(!opened.contains { $0.title == openStorage })
        // The disk is full: a row to open Storage is due.
        services.capture.showOnStage(.couldNotSave(.diskFull))
        #expect(holds(menu, opened))
        controller.sourceRows[.audio]!.toggle()
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn)
        #expect(controller.sourceRows[.audio]!.isOn)
        #expect(holds(menu, opened))
        controller.header.toggle()
        #expect(!preferences.isRecordingEnabled)
        #expect(controller.header.statusLine == "Recording Paused")
        #expect(controller.sourceRows[.audio]!.enclosingMenuItem?.isEnabled == false)
        #expect(holds(menu, opened))
        controller.header.toggle()
        #expect(controller.sourceRows[.audio]!.enclosingMenuItem?.isEnabled == true)
        #expect(holds(menu, opened))

        controller.menuDidClose(menu)
        #expect(holds(menu, opened))
        controller.menuNeedsUpdate(menu)
        #expect(menu.items.prefix(9).elementsEqual(opened.prefix(9), by: ===))
        #expect(menu.items.contains { $0.title == openStorage })
    }

    /// A menu's window never becomes key; while the header is in it, the window has the key
    /// appearance, so that its switch draws in the accent colour.
    @Test func theHeadersWindowDrawsItsControlsAsActive() async throws {
        let (services, _) = try await services()
        let controller = StatusItemController(services: services, statusBar: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 36), styleMask: .borderless, backing: .buffered, defer: true)
        let hasKeyAppearance = { window.value(forKey: "hasKeyAppearance") as? Bool }
        #expect(hasKeyAppearance() == false)
        window.contentView?.addSubview(controller.header)
        #expect(hasKeyAppearance() == true)
        #expect(!window.isKeyWindow)
        controller.header.removeFromSuperview()
        #expect(hasKeyAppearance() == false)
    }

    /// Sound is recorded only while recording is on: while it is off, Audio is dimmed and keeps
    /// the user's choice. A click on Audio, or Return or Space, turns it on and off in place, and
    /// its circle shows which.
    @Test func audioWaitsForRecordingAndToggles() async throws {
        let (services, preferences) = try await services()
        let controller = StatusItemController(services: services, statusBar: nil)
        let row = controller.sourceRows[.audio]!
        let item = controller.menu.items[4]
        let items = controller.menu.items
        #expect(item.view === row)
        #expect(item.isEnabled)
        #expect(!row.isOn)
        #expect(row.accessibilityRole() == .checkBox)
        #expect(row.accessibilitySubrole() == .switch)
        #expect(row.accessibilityLabel() == "Audio Recording")
        #expect(row.accessibilityHelp() == "Off")
        #expect(row.accessibilityValue() as? NSNumber == false)

        // Recording off: Audio is dimmed and keeps its choice.
        preferences.isRecordingEnabled = false
        #expect(!item.isEnabled)
        #expect(!row.isEnabled)
        preferences.audioRecording = .on
        #expect(row.isOn)
        #expect(row.accessibilityValue() as? NSNumber == true)

        // A dimmed row cannot be chosen, by any means.
        click(row)
        await services.permissions.settle()
        press("\r", on: row)
        await services.permissions.settle()
        #expect(!row.accessibilityPerformPress())
        controller.menu.performActionForItem(at: 3)
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn)

        // Recording on: Audio turns on and off. The test's Mac has no sound.
        preferences.audioRecording = .off
        preferences.isRecordingEnabled = true
        #expect(item.isEnabled)
        click(row)
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn)
        #expect(row.isOn)
        #expect(row.accessibilityValue() as? NSNumber == true)
        // What is recorded is said, the Mac's sound, and that the test's Mac has no microphone.
        #expect(row.accessibilityHelp() == "Mac, No Microphone")
        press(" ", on: row)
        await services.permissions.settle()
        #expect(!preferences.audioRecording.isOn)
        press("\r", on: row)
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn)
        #expect(row.accessibilityPerformPress())
        await services.permissions.settle()
        #expect(!preferences.audioRecording.isOn)
        #expect(row.accessibilityValue() as? NSNumber == false)
        // The header and the sources stayed in place; the rows under them follow what sound needs.
        #expect(controller.menu.items.prefix(9).elementsEqual(items.prefix(9), by: ===))
    }
}
