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

    @Test func theMenuIsReadyBeforeItOpensAndFollowsPermissions() throws {
        var granted = Set(Permission.allCases)
        let (services, _) = try services { granted.contains($0) }
        let controller = StatusItemController(services: services, statusBar: nil)
        let titles = { controller.menu.items.map(\.title) }
        #expect(Array(titles().prefix(2)) == ["Computer History", "Audio"])
        #expect(controller.menu.items[0].view === controller.header)
        #expect(controller.menu.items[2].isSeparatorItem)
        #expect(titles().contains("Search Computer History…"))
        #expect(titles().last == "Quit")

        // A missing permission comes under the header and Audio, with the way to allow it.
        granted.remove(.accessibility)
        services.permissions.check()
        let allow = controller.menu.items[3]
        #expect(allow.title == "Allow \(try #require(Permission.accessibility.settingsName))…")
        #expect(allow.subtitle == Permission.accessibility.consequence)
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

    /// The header's switch is the recording setting, and its status line follows capture.
    @Test(.timeLimit(.minutes(1))) func theHeaderFollowsRecording() async throws {
        let (services, preferences) = try services { $0 != .screenRecording }
        let controller = StatusItemController(services: services, statusBar: nil)
        let header = controller.header
        #expect(header.toggle.state == .on)

        // Recording is on but not allowed: the line says why.
        services.capture.restart(after: .zero)
        while services.capture.state != .needsPermission { try await Task.sleep(for: .milliseconds(10)) }
        #expect(header.statusLine == StatusItemController.statusLine(isRecordingEnabled: true, state: .needsPermission))
        #expect(header.toggle.state == .on)

        // The switch turns recording off, and the line says so at once.
        header.toggle.performClick(nil)
        #expect(!preferences.isRecordingEnabled)
        #expect(header.toggle.state == .off)
        #expect(header.statusLine == "Not Recording")
        #expect(header.toggle.accessibilityRole() != nil)
        #expect(header.toggle.accessibilityLabel() == "Computer History")

        // The header item's own action, which the keyboard sends, turns it on again.
        controller.menu.performActionForItem(at: 0)
        #expect(preferences.isRecordingEnabled)
        #expect(header.toggle.state == .on)
        await services.capture.shutDown()

        header.frame.size.width = max(header.frame.width, 260)
        let window = NSWindow(contentRect: header.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = header
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(header, appearance: appearance, name: "status-menu-header-\(name)")
        }
    }

    /// Sound is recorded only while recording is on: while it is off, Audio is dimmed and keeps
    /// the user's choice. Choosing Audio turns it on and off, and its circle shows which.
    @Test func audioWaitsForRecordingAndToggles() throws {
        let (services, preferences) = try services()
        let controller = StatusItemController(services: services, statusBar: nil)
        let audioIndex = { try #require(controller.menu.items.firstIndex { $0.title == "Audio" }) }
        let audio = { controller.menu.items[try audioIndex()] }
        #expect(try audio().isEnabled)
        #expect(try audio().subtitle == "Mac and Microphone")
        #expect(try audio().image?.size == NSSize(width: CircleSymbol.diameter, height: CircleSymbol.diameter))
        #expect(try audio().preferredImageVisibility == .visible)
        #expect(try audio().state == .off)
        #expect(try audio().accessibilityRole() == .checkBox)
        #expect(try audio().accessibilitySubrole() == .switch)
        #expect(try audio().accessibilityValue() as? NSNumber == false)

        // Recording off: Audio is dimmed and keeps its choice.
        preferences.isRecordingEnabled = false
        #expect(try !audio().isEnabled)
        preferences.isAudioRecordingEnabled = true
        #expect(try !audio().isEnabled)
        #expect(try audio().accessibilityValue() as? NSNumber == true)

        // A dimmed item cannot be chosen.
        controller.menu.performActionForItem(at: try audioIndex())
        #expect(preferences.isAudioRecordingEnabled)

        // Recording on: choosing Audio turns it on and off. The test's Mac has no sound.
        preferences.isAudioRecordingEnabled = false
        preferences.isRecordingEnabled = true
        controller.menu.performActionForItem(at: try audioIndex())
        #expect(preferences.isAudioRecordingEnabled)
        #expect(try audio().accessibilityValue() as? NSNumber == true)
        controller.menu.performActionForItem(at: try audioIndex())
        #expect(!preferences.isAudioRecordingEnabled)
        #expect(try audio().accessibilityValue() as? NSNumber == false)
        #expect(try audio().isEnabled)
    }
}
