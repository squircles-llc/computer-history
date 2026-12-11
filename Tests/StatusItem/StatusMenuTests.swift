import AppKit
import Testing
@testable import App

/// The menu bar menu, made before it is opened: the header with the switch for recording and
/// its status line, the Audio row, and the permissions that are missing. Images of the header
/// go to the preview folder when one is given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder) struct StatusMenuTests {
    private func services(granted: @escaping (Permission) -> Bool = { _ in true }) throws -> (AppServices, Preferences) {
        let directory = TemporaryFolder.current.appending(path: "StatusMenuTests-\(UUID().uuidString)")
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "StatusMenuTests-\(UUID().uuidString)")))
        let services = AppServices(
            preferences: preferences,
            library: try Library(location: LibraryLocation(directory: directory)), seeds: IdentifierSeeds(chunk: 1, frame: 1),
            system: .test(isGranted: granted)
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

    @Test func theMenuIsReadyBeforeItOpensAndFollowsPermissions() throws {
        var granted = Set(Permission.allCases)
        let (services, _) = try services { granted.contains($0) }
        let controller = StatusItemController(services: services, statusBar: nil)
        let titles = { controller.menu.items.map(\.title) }
        #expect(Array(titles().prefix(2)) == ["Computer History", "Audio"])
        #expect(controller.menu.items[0].view === controller.header)
        #expect(controller.menu.items[1].view === controller.audioRow)
        #expect(controller.menu.items[2].isSeparatorItem)
        #expect(titles().contains("Search Computer History…"))
        #expect(titles().last == "Quit")

        // An update that changes nothing leaves every item as it is, so that an open menu keeps
        // its selection.
        let before = controller.menu.items
        services.permissions.check()
        #expect(holds(controller.menu, before))

        // A missing permission comes under the header and Audio, with the way to allow it.
        granted.remove(.accessibility)
        services.permissions.check()
        let allow = controller.menu.items[3]
        #expect(allow.title == "Allow \(try #require(Permission.accessibility.settingsName))…")
        #expect(allow.subtitle == Permission.accessibility.consequence)
        #expect(controller.menu.items[0] === before[0] && controller.menu.items[1] === before[1])
        // Sound is not on, so its permissions are not asked for.
        granted.remove(.microphone)
        services.permissions.check()
        #expect(titles().filter { $0.hasPrefix("Allow") }.count == 1)
    }

    /// The status line says the state as it is: whether recording is on, and when it is on
    /// but nothing is recorded, why.
    @Test func theStatusLineSaysTheStateAsItIs() {
        let privacy = SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings
        let expected: [(CaptureController.State, String)] = [
            (.capturing, "Recording"),
            (.paused, "Not Recording"),
            (.displaysAsleep, "Displays Asleep"),
            (.needsPermission, "Not Allowed in \(privacy)"),
            (.failed, "Could Not Be Captured"),
        ]
        for (state, line) in expected {
            #expect(StatusItemController.statusLine(isRecordingEnabled: true, state: state) == line)
            // With the switch off nothing else matters, also while capture is still stopping.
            #expect(StatusItemController.statusLine(isRecordingEnabled: false, state: state) == "Not Recording")
        }
    }

    /// The header's switch is the recording setting, and its status line follows capture. The
    /// switch, a click anywhere on the row, and Return or Space turn it, in place.
    @Test(.timeLimit(.minutes(1))) func theHeaderFollowsRecording() async throws {
        let (services, preferences) = try services { $0 != .screenRecording }
        let controller = StatusItemController(services: services, statusBar: nil)
        let header = controller.header
        let items = controller.menu.items
        #expect(header.toggleSwitch.state == .on)

        // Recording is on but not allowed: the line says why.
        services.capture.restart(after: .zero)
        while services.capture.state != .needsPermission { try await Task.sleep(for: .milliseconds(10)) }
        #expect(header.statusLine == StatusItemController.statusLine(isRecordingEnabled: true, state: .needsPermission))
        #expect(header.toggleSwitch.state == .on)

        // The switch turns recording off, and the line says so at once.
        header.toggleSwitch.performClick(nil)
        #expect(!preferences.isRecordingEnabled)
        #expect(header.toggleSwitch.state == .off)
        #expect(header.statusLine == "Not Recording")
        #expect(header.toggleSwitch.accessibilityRole() != nil)
        #expect(header.toggleSwitch.accessibilityLabel() == "Computer History")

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
        header.update(isOn: false, status: "Not Recording")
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
    /// header and Audio change in place; the rows under them follow when the menu closes.
    @Test func anOpenMenuKeepsItsItems() throws {
        let (services, preferences) = try services { $0 != .microphone }
        let controller = StatusItemController(services: services, statusBar: nil)
        let menu = controller.menu
        let allowMicrophone = "Allow \(try #require(Permission.microphone.settingsName))…"
        controller.menuWillOpen(menu)
        let opened = menu.items
        #expect(!opened.contains { $0.title == allowMicrophone })
        // Audio on needs the microphone, which is not allowed: a row to allow it is due.
        controller.audioRow.toggle()
        #expect(preferences.isAudioRecordingEnabled)
        #expect(controller.audioRow.isOn)
        #expect(holds(menu, opened))
        controller.header.toggle()
        #expect(!preferences.isRecordingEnabled)
        #expect(controller.header.statusLine == "Not Recording")
        #expect(!opened[1].isEnabled)
        #expect(holds(menu, opened))
        controller.header.toggle()
        #expect(opened[1].isEnabled)
        #expect(holds(menu, opened))

        controller.menuDidClose(menu)
        #expect(menu.items[0] === opened[0] && menu.items[1] === opened[1])
        #expect(menu.items.contains { $0.title == allowMicrophone })
    }

    /// A menu's window never becomes key; while the header is in it, the window has the key
    /// appearance, so that its switch draws in the accent colour.
    @Test func theHeadersWindowDrawsItsControlsAsActive() throws {
        let (services, _) = try services()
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
    @Test func audioWaitsForRecordingAndToggles() throws {
        let (services, preferences) = try services()
        let controller = StatusItemController(services: services, statusBar: nil)
        let row = controller.audioRow
        let item = controller.menu.items[1]
        let items = controller.menu.items
        #expect(item.view === row)
        #expect(item.isEnabled)
        #expect(!row.isOn)
        #expect(row.accessibilityRole() == .checkBox)
        #expect(row.accessibilitySubrole() == .switch)
        #expect(row.accessibilityLabel() == "Audio")
        #expect(row.accessibilityHelp() == "Mac and Microphone")
        #expect(row.accessibilityValue() as? NSNumber == false)

        // Recording off: Audio is dimmed and keeps its choice.
        preferences.isRecordingEnabled = false
        #expect(!item.isEnabled)
        #expect(!row.isEnabled)
        preferences.isAudioRecordingEnabled = true
        #expect(row.isOn)
        #expect(row.accessibilityValue() as? NSNumber == true)

        // A dimmed row cannot be chosen, by any means.
        click(row)
        press("\r", on: row)
        #expect(!row.accessibilityPerformPress())
        controller.menu.performActionForItem(at: 1)
        #expect(preferences.isAudioRecordingEnabled)

        // Recording on: Audio turns on and off. The test's Mac has no sound.
        preferences.isAudioRecordingEnabled = false
        preferences.isRecordingEnabled = true
        #expect(item.isEnabled)
        click(row)
        #expect(preferences.isAudioRecordingEnabled)
        #expect(row.isOn)
        #expect(row.accessibilityValue() as? NSNumber == true)
        press(" ", on: row)
        #expect(!preferences.isAudioRecordingEnabled)
        press("\r", on: row)
        #expect(preferences.isAudioRecordingEnabled)
        #expect(row.accessibilityPerformPress())
        #expect(!preferences.isAudioRecordingEnabled)
        #expect(row.accessibilityValue() as? NSNumber == false)
        // The header and Audio stayed in place; the rows under them follow what sound needs.
        #expect(controller.menu.items[0] === items[0] && controller.menu.items[1] === items[1])
    }
}
