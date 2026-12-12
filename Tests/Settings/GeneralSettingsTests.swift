import AppKit
import Testing
@testable import App

/// Settings, General.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct GeneralSettingsTests {
    /// The reminder's switch is dimmed while notifications are turned off, with a note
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
        let (pane, window) = settingsPane(.general, services: services)
        defer { window.close() }
        let row = try #require(pane.rowView("general.reminder"))
        let toggle = try #require(row.toggle)
        let button = try #require(row.noteButton)
        func set(_ state: PermissionState) {
            notifications = state
            services.permissions.check()
        }
        func height() -> CGFloat {
            pane.view.layoutSubtreeIfNeeded()
            return row.frame.height
        }

        // Not decided: the request comes at the first pause, so the switch can be used.
        pane.viewWillAppear()
        #expect(toggle.isEnabled && toggle.state == .on && row.noteText.isEmpty && button.isHidden)
        let heightWithoutNote = height()
        #expect(heightWithoutNote > 0)

        // Turned off: dimmed, keeping its value, with the note and the button.
        set(.refused)
        #expect(!toggle.isEnabled && toggle.state == .on)
        #expect(row.noteText == "Notifications are turned off for \(LocalizedText.appName).")
        #expect(button.title == SettingsCatalog.reminderButtonTitle() && !button.isHidden)
        #expect(height() > heightWithoutNote)
        button.sendAction(button.action, to: button.target)
        #expect(record.opened == [.notifications] && record.asked.isEmpty)

        // Not shown on the desktop: reminders still reach Notification Center.
        set(.limited)
        #expect(toggle.isEnabled && row.noteText == Permission.notifications.advice(in: .limited))
        button.sendAction(button.action, to: button.target)
        #expect(record.opened == [.notifications, .notifications])

        // Allowed: the note goes, and the row is as high as before.
        set(.allowed)
        #expect(toggle.isEnabled && row.noteText.isEmpty && button.isHidden)
        #expect(height() == heightWithoutNote)

        // The button is named after the pane it opens, as Date & Time's "Open Privacy Settings…".
        #expect(SettingsCatalog.reminderButtonTitle() == "Open Notifications Settings…" || Permission.notifications.settingsPlace == SystemSettingsNames.systemSettings)
    }
}
