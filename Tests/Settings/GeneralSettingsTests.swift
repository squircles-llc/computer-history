import AppKit
import Testing
@testable import App

/// Settings, General. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct GeneralSettingsTests {
    /// The reminder's checkbox is dimmed while notifications are turned off, with a note
    /// and a button to the app's page in Notifications under it; the note says what the
    /// user does not see while they are not shown on the desktop; and both go when
    /// notifications are allowed, while the pane is shown.
    @Test func theReminderSaysWhenNotificationsAreOffOrNotShown() async throws {
        @MainActor final class Record { var asked: [Permission] = []; var opened: [Permission] = [] }
        let record = Record()
        var notifications = PermissionState.notDecided
        var system = SystemSources.test()
        system.permissions.state = { $0 == .notifications ? notifications : .allowed }
        system.permissions.ask = { record.asked.append($0) }
        system.permissions.openSettings = { record.opened.append($0) }
        let directory = TemporaryFolder.current.appending(path: "GeneralSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "GeneralSettingsTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let pane = GeneralSettingsViewController(services: services, title: "General", symbolName: "gearshape")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let checkbox = pane.reminderCheckbox
        let button = pane.reminderSettingsButton
        func set(_ state: PermissionState) {
            notifications = state
            services.permissions.check()
        }

        // Not decided: the request comes at the first pause, so the checkbox is enabled.
        pane.viewWillAppear()
        pane.viewDidAppear()
        #expect(checkbox.isEnabled && checkbox.state == .on && pane.reminderAdvice == nil)
        let heightWithoutNote = pane.preferredContentSize.height
        #expect(heightWithoutNote > 0)

        // Turned off: dimmed, keeping its value, with the note and the button.
        set(.refused)
        #expect(!checkbox.isEnabled && checkbox.state == .on)
        #expect(pane.reminderAdvice == "Notifications are turned off for Computer History.")
        #expect(button.title == GeneralSettingsViewController.reminderButtonTitle && !button.isHidden)
        #expect(pane.preferredContentSize.height > heightWithoutNote)
        button.sendAction(button.action, to: button.target)
        #expect(record.opened == [.notifications] && record.asked.isEmpty)

        // Not shown on the desktop: reminders still reach Notification Center.
        set(.limited)
        #expect(checkbox.isEnabled && pane.reminderAdvice == Permission.notifications.advice(in: .limited))
        button.sendAction(button.action, to: button.target)
        #expect(record.opened == [.notifications, .notifications])

        // Allowed: the note goes, and the pane is as high as before.
        set(.allowed)
        #expect(checkbox.isEnabled && pane.reminderAdvice == nil && button.isHidden)
        #expect(pane.preferredContentSize.height == heightWithoutNote)

        // The button is named after the pane it opens, as Date & Time's "Open Privacy Settings…".
        #expect(GeneralSettingsViewController.reminderButtonTitle == "Open Notifications Settings…" || Permission.notifications.settingsPlace == SystemSettingsNames.systemSettings)

        for state in [PermissionState.refused, .limited, .allowed] {
            set(state)
            window.setContentSize(pane.preferredContentSize)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                try PreviewImage.write(pane.view, appearance: appearance, name: "settings-general-notifications-\(state.rawValue)-\(name)")
            }
        }
    }
}
