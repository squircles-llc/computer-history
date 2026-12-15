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
            LocalizedText.appName, "", "Screen", "Window Text", "Audio", "Typed Text", "Clipboard", "Now Playing", "Other Devices", "",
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
        #expect(opened == [SettingsDestination(.windowText, row: "windowText.permissions.\(Permission.accessibility.rawValue)")])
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
        #expect(controller.sourceRows[.audio]?.permissionButton == nil)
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
        #expect(opened == SettingsDestination(.windowText, row: "windowText.permissions.accessibility"))
        #expect(preferences.records(.windowText))
        states[.accessibility] = .allowed
        click(row)
        await services.permissions.settle()
        #expect(!preferences.records(.windowText))
    }

    /// Both switches show the same preference even if only one input can record, or
    /// when a click on the menu row must ask for both permissions instead of stopping.
    @Test(arguments: [Permission.microphone, .systemAudio, nil])
    func audioIsTheSameSwitchInTheMenuAndSettings(allowed: Permission?) async throws {
        let device = MicrophoneDevice(id: 1, uid: "built-in", name: "Microphone", transport: "bltn")
        let (services, preferences) = try await services(
            granted: { !$0.isForSound || $0 == allowed }, microphones: { .record([device]) }
        )
        let (pane, window) = settingsPane(.audio, services: services, apps: AppCatalog())
        defer { window.close() }
        let toggle = try #require(pane.rowView("audio.recording")?.toggle)
        let controller = StatusItemController(services: services, statusBar: nil)
        let row = try #require(controller.sourceRows[.audio])
        var opened: [SettingsDestination?] = []
        controller.onOpenSettings = { opened.append($0) }
        func check(_ isOn: Bool) {
            #expect(preferences.audioRecording == (isOn ? .on : .off))
            #expect(row.isOn == isOn)
            #expect(toggle.state == (isOn ? .on : .off))
        }
        func chooseInSettings(_ state: NSControl.StateValue) {
            toggle.state = state
            toggle.sendAction(toggle.action, to: toggle.target)
        }
        check(false)
        #expect(row.subtitle == "Off")
        click(row)
        await services.permissions.settle()
        check(true)
        #expect(opened.isEmpty)
        if let allowed {
            #expect(row.isRecording && row.subtitle == (allowed == .microphone ? "Microphone Only" : "Mac Only"))
            #expect(row.permissionButton != nil)
            click(row)
            await services.permissions.settle()
            check(false)
            #expect(opened.isEmpty)
            chooseInSettings(.on)
            check(true)
            #expect(row.isRecording && row.permissionButton != nil)
        } else {
            #expect(!row.isRecording && row.subtitle == "Needs Permission" && row.permissionButton == nil)
            click(row)
            await services.permissions.settle()
            check(true)
            let ids = ["audio.permissions.systemSound", "audio.permissions.microphone"]
            #expect(opened == [SettingsDestination(.audio, rows: ids)])
            await pane.reveal(ids)
            for id in ids {
                let permission = try #require(pane.rowView(id))
                #expect(permission.subviews.contains { $0 is SettingsFillView && $0.alphaValue > 0 })
            }
        }
        chooseInSettings(.off)
        check(false)
        #expect(row.subtitle == "Off" && row.permissionButton == nil)
        await services.audio.stop()
    }

    /// With one permission, Audio toggles and its button asks for the missing one.
    /// With neither, the whole row asks for both.
    @Test(.timeLimit(.minutes(1))) func audioWithOnePermissionTogglesAndItsButtonAsks() async throws {
        @MainActor final class Permissions {
            var states: [Permission: PermissionState] = [.microphone: .refused]
            var asked: [Permission] = []
        }
        let permissions = Permissions()
        let device = MicrophoneDevice(id: 1, uid: "built-in", name: "Microphone", transport: "bltn")
        var system = SystemSources.test()
        system.permissions = PermissionSystem(
            state: { permissions.states[$0] ?? .allowed }, ask: { permissions.asked.append($0) }, openSettings: { _ in }, isSettingsOpen: { false }
        )
        system.sound.microphoneChoice = { _ in .record([device]) }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "StatusMenuTests-\(UUID().uuidString)")))
        let services = await AppServices(
            preferences: preferences,
            library: try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "StatusMenuTests-\(UUID().uuidString)"))),
            seeds: IdentifierSeeds(chunk: 1, frame: 1), system: system
        )
        let controller = StatusItemController(services: services, statusBar: nil)
        var opened: [SettingsDestination?] = []
        controller.onOpenSettings = { opened.append($0) }
        let row = try #require(controller.sourceRows[.audio])
        let items = controller.menu.items
        controller.menuWillOpen(controller.menu)
        defer { controller.menuDidClose(controller.menu) }

        // A refused microphone. The button names what is not recorded and where to allow it.
        click(row)
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn)
        #expect(services.recording.recordsMacSound)
        #expect(row.subtitle == "Mac Only" && row.isRecording)
        #expect(row.frame.height == CircleToggleRowView.height)
        let button = try #require(row.permissionButton)
        #expect(button.isEnabled && button.title == Permission.microphone.allowTitle)
        #expect(!button.isAccessibilityElement())
        #expect(row.accessibilityChildren()?.contains { ($0 as? NSButton) === button } != true)
        #expect(row.accessibilityCustomActions()?.count == 1)
        #expect(button.toolTip?.contains(Permission.microphone.consequence) == true)
        #expect(button.toolTip?.contains(Permission.microphone.allowTitle) == true)
        #expect(row.accessibilitySubrole() == .switch)
        #expect(row.accessibilityHelp()?.contains(Permission.microphone.consequence) == true)
        let action = try #require(row.accessibilityCustomActions()?.first)
        #expect(action.name == Permission.microphone.allowTitle)
        let destination = SettingsDestination(.audio, row: "audio.permissions.\(Permission.microphone.rawValue)")
        // Click, VoiceOver and the keyboard each ask, leaving Audio on.
        button.performClick(nil)
        await services.permissions.settle()
        #expect(opened == [destination])
        #expect(action.handler?() == true)
        await services.permissions.settle()
        press("\u{f703}", on: row)
        press("\r", on: row)
        await services.permissions.settle()
        #expect(opened == [destination, destination, destination])
        #expect(preferences.audioRecording.isOn)

        // Back on the switch, Return turns Audio off. The button disappears with its action.
        press("\u{f702}", on: row)
        press("\r", on: row)
        await services.permissions.settle()
        #expect(!preferences.audioRecording.isOn)
        #expect(row.permissionButton == nil && row.subtitle == "Off")
        #expect(row.accessibilityCustomActions()?.isEmpty != false)
        #expect(action.handler?() == false)
        click(row)
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn && row.permissionButton != nil)
        #expect(opened.count == 3)
        #expect(controller.menu.items[4].view === row)
        #expect(holds(controller.menu, items))
        // Paused, nothing is asked for.
        preferences.isRecordingEnabled = false
        #expect(row.permissionButton == nil && row.subtitle == "Recording Paused")
        preferences.isRecordingEnabled = true
        #expect(row.permissionButton != nil)

        // Closing the menu before the answer cancels the permission window, even if
        // the menu has already opened again. A click to stop still takes effect.
        let newButton = try #require(row.permissionButton)
        newButton.performClick(nil)
        controller.menuDidClose(controller.menu)
        controller.menuWillOpen(controller.menu)
        await services.permissions.settle()
        #expect(opened.count == 3 && permissions.asked.isEmpty)
        click(row)
        controller.menuDidClose(controller.menu)
        await services.permissions.settle()
        #expect(!preferences.audioRecording.isOn)
        controller.menuWillOpen(controller.menu)
        click(row)
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn)

        // The Mac's sound never asked for. Tab selects its button and Space asks once.
        permissions.states = [.systemAudio: .notDecided]
        await services.permissions.check().value
        #expect(services.recording.recordsMicrophone)
        #expect(row.subtitle == "Microphone Only" && row.isRecording)
        let other = try #require(row.permissionButton)
        #expect(other.title == "Allow Mac Audio…")
        #expect(!other.isAccessibilityElement())
        #expect(row.accessibilityCustomActions()?.first?.name == other.title)
        #expect(row.accessibilityHelp()?.contains(Permission.systemAudio.consequence) == true)
        #expect(other.toolTip?.contains(Permission.systemAudio.consequence) == true)
        #expect(action.handler?() == false)
        button.performClick(nil)
        await services.permissions.settle()
        #expect(permissions.asked.isEmpty)
        press("\t", on: row)
        press(" ", on: row)
        await services.permissions.settle()
        while permissions.asked.isEmpty {
            try Task.checkCancellation()
            await Task.yield()
        }
        await services.permissions.settle()
        #expect(permissions.asked == [.systemAudio])
        #expect(opened.count == 3)
        #expect(preferences.audioRecording.isOn)

        // A grant since the button appeared: the click clears the button in place,
        // without a request or Settings. The row stays a switch.
        permissions.states = [:]
        other.performClick(nil)
        await services.permissions.settle()
        #expect(permissions.asked == [.systemAudio] && opened.count == 3)
        #expect(row.subtitle == "Mac and Microphone" && row.isRecording)
        #expect(row.permissionButton == nil)

        // Neither permission: the row asks for both, without a separate button.
        permissions.states = [.systemAudio: .refused, .microphone: .refused]
        await services.permissions.check().value
        #expect(row.subtitle == "Needs Permission" && !row.isRecording && row.permissionButton == nil)
        click(row)
        await services.permissions.settle()
        #expect(preferences.audioRecording.isOn)
        #expect(opened.last == SettingsCatalog.destination(of: [.systemAudio, .microphone], on: .audio))
        #expect(controller.menu.items.elementsEqual(items, by: ===))
        await services.audio.stop()
    }

    /// AppKit releases its highlight on mouse-up. With the pointer stationary, the row
    /// keeps its selection through updates, even as its button comes and goes.
    @Test func hoverFollowsThePointerAcrossSourceChanges() async throws {
        let (services, preferences) = try await services(granted: { $0 != .microphone })
        let controller = StatusItemController(services: services, statusBar: nil)
        let row = try #require(controller.sourceRows[.audio])
        let next = try #require(controller.sourceRows[.recorded(.typedText)])
        let items = controller.menu.items
        controller.menuWillOpen(controller.menu)
        click(row)
        await services.permissions.settle()
        #expect(row.showsSelection && row.permissionButton != nil)
        click(row)
        await services.permissions.settle()
        #expect(row.showsSelection && row.permissionButton == nil)
        preferences.setRecords(.clipboard, true)
        #expect(row.showsSelection && !next.showsSelection)
        #expect(holds(controller.menu, items))
        controller.menu(controller.menu, willHighlight: next.enclosingMenuItem)
        #expect(!row.showsSelection)
        click(next)
        await services.permissions.settle()
        #expect(next.showsSelection)
        let exit = try #require(NSEvent.enterExitEvent(
            with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        next.mouseExited(with: exit)
        #expect(!next.showsSelection)
        click(next)
        await services.permissions.settle()
        #expect(next.showsSelection)
        controller.menuDidClose(controller.menu)
        #expect(!next.showsSelection)
        await services.audio.stop()
    }

    /// Sample the circle under and at the edge of an item. It keeps the same fill up
    /// to its edge, in the accent for a source that records and a neutral fill otherwise.
    @Test func theMenusCirclesFollowTheWiFiMenu() throws {
        #expect(CircleSymbol.diameter == 26 && CircleToggleRowView.textSpacing == 8)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            for isOn in [false, true] {
                let image = CircleSymbol.image(symbolName: "display", isOn: isOn)
                let rep = try #require(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 52, pixelsHigh: 52, bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                ))
                rep.size = image.size
                let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
                appearance.performAsCurrentDrawingAppearance {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = context
                    image.draw(at: .zero, from: .zero, operation: .copy, fraction: 1)
                    (isOn ? NSColor.controlAccentColor : .secondarySystemFill).setFill()
                    NSBezierPath(rect: NSRect(x: 0, y: 0, width: 2, height: 2)).fill()
                    NSGraphicsContext.restoreGraphicsState()
                }
                let expected = try #require(rep.colorAt(x: 1, y: 50))
                #expect(rep.colorAt(x: 26, y: 4) == expected)
                #expect(rep.colorAt(x: 26, y: 1) == expected)
            }
        }
    }

    /// A state of the recorders. The microphones were looked for, unless `lookedForMicrophones`
    /// is false; the look found the one recorded, or none.
    private static func recording(
        _ screen: CaptureController.State, isRecordingEnabled: Bool = true, isLogging: Bool = true, macSound: Bool = false, microphone: Bool = false,
        microphonePermission: PermissionState = .allowed, systemSoundPermission: PermissionState? = nil, microphonesLeftOut: Bool = false,
        lookedForMicrophones: Bool = true, displaysAreAsleep: Bool = false
    ) -> RecordingState {
        let microphones = microphone ? [MicrophoneDevice(id: 1, uid: "built-in", name: "Microphone", transport: "bltn")] : []
        return RecordingState(
            isRecordingEnabled: isRecordingEnabled, screen: screen,
            sound: SoundCaptureStatus(
                isOn: macSound || microphone || systemSoundPermission != nil, isTappingMacSound: macSound,
                hasMicrophone: lookedForMicrophones && microphonePermission == .allowed && !microphonesLeftOut ? microphone : nil, microphones: microphones,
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
            .screen: "screen.records", .windowText: "windowText.records", .typedText: "keyboardAndClicks.typedText", .clipboard: "clipboard.records",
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

    /// Sound that cannot be saved is said under Audio, and gives the warning the screen gives.
    @Test func soundThatCannotBeSavedGivesTheSameWarning() {
        var recording = Self.recording(.capturing, macSound: true, microphone: true)
        #expect(recording.failures.isEmpty)
        for (reason, text) in [(StorageFailure.diskFull, "Not Enough Storage"), (nil, "Can’t Save Recordings")] as [(StorageFailure?, String)] {
            recording.sound.storage = .notStoring(reason)
            let status = StatusItemController.audioStatus(.on, recording: recording)
            #expect(status.text == text && !status.isRecording)
            #expect(!recording.recordsSound && recording.failures == [.couldNotSave(reason)])
            #expect(StatusItemController.offersStorage(recording) == (reason == .diskFull))
        }
        // The same reason is said once.
        recording.screen = .couldNotSave(nil)
        #expect(recording.failures == [.couldNotSave(nil)])
        // While Audio is off, nothing of it fails.
        recording.sound.isOn = false
        recording.screen = .capturing
        #expect(recording.failures.isEmpty)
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
        #expect(subtitle(.thisTimeOnly, Self.recording(.capturing, microphone: true)) == "Microphone, This Time Only")
        // Audio on, nothing recorded yet, every permission given.
        var starting = Self.recording(.capturing, systemSoundPermission: .allowed)
        starting.sound.isOn = false
        #expect(subtitle(.on, starting) == "Not Recording")
        // The Mac's sound allowed and its tap not started yet: it is not recorded.
        #expect(subtitle(.on, Self.recording(.capturing, systemSoundPermission: .allowed)) == "Not Recording")
        // While the microphones are still looked for, none is said to be missing.
        #expect(subtitle(.on, Self.recording(.capturing, macSound: true, lookedForMicrophones: false)) == "Mac")
        // A chosen microphone that could not be opened is not missing either.
        var unopened = Self.recording(.capturing, macSound: true)
        unopened.sound.hasMicrophone = true
        #expect(subtitle(.on, unopened) == "Mac")
        // Both permissions missing: nothing is recorded, and the row asks for them.
        #expect(subtitle(.on, Self.recording(.capturing, microphonePermission: .refused, systemSoundPermission: .refused)) == "Needs Permission")
        let both = StatusItemController.audioStatus(.on, recording: Self.recording(.capturing, microphonePermission: .notDecided, systemSoundPermission: .refused))
        #expect(both.missing == [.systemAudio, .microphone] && both.text == "Needs Permission" && both.partlyMissing == nil)
        // One missing: the row toggles Audio and its button asks for what is missing.
        #expect(subtitle(.on, Self.recording(.capturing, macSound: true, microphonePermission: .refused)) == "Mac Only")
        #expect(subtitle(.on, Self.recording(.capturing, microphone: true)) == "Microphone Only")
        let microphoneMissing = StatusItemController.audioStatus(.on, recording: Self.recording(.capturing, macSound: true, microphonePermission: .refused))
        #expect(microphoneMissing.missing.isEmpty && microphoneMissing.partlyMissing == .microphone)
        let macMissing = StatusItemController.audioStatus(.on, recording: Self.recording(.capturing, microphone: true, systemSoundPermission: .notDecided))
        #expect(macMissing.missing.isEmpty && macMissing.partlyMissing == .systemAudio && macMissing.isRecording)
        // Nothing is asked for while Audio is off or recording is paused.
        #expect(StatusItemController.audioStatus(.off, recording: Self.recording(.capturing, macSound: true, microphonePermission: .refused)).partlyMissing == nil)
        #expect(StatusItemController.audioStatus(.on, recording: Self.recording(.paused, isRecordingEnabled: false, microphonePermission: .refused)).partlyMissing == nil)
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
        let asksBeforeQuitting = { QuitConfirmation.asks(about: nil, recordingIsEnabled: services.recording.isRecordingEnabled) }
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
        services.capture.show(.couldNotSave(.diskFull))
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
    @Test(.timeLimit(.minutes(1))) func audioWaitsForRecordingAndToggles() async throws {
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
        #expect(row.accessibilityLabel() == "Audio")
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
        controller.menu.performActionForItem(at: 4)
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
        // The first report includes the microphone check, even before the next main turn.
        #expect(row.accessibilityHelp() == "Mac, No Microphone")
        #expect(controller.sourceRows[.audio]?.permissionButton == nil)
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
        #expect(controller.menu.items.prefix(10).elementsEqual(items.prefix(10), by: ===))
        await services.audio.stop()
    }
}
