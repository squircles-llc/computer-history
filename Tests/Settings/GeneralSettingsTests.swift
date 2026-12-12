import AppKit
import Testing
@testable import App

/// Settings, General.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct GeneralSettingsTests {
    /// The reminder's switch is dimmed while notifications are turned off, keeping its value;
    /// the Notifications row under it, in the same group, says the state and has the button
    /// that allows them.
    @Test func theReminderIsDimmedWhileNotificationsAreOff() async throws {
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
        let place = try #require(SettingsCatalog.destination(of: .notifications).row)
        let group = try #require(pane.groupViews.first { $0.rowViews.contains { $0 === row } })
        let permission = try #require(group.rowViews.first { $0.row.id == place })
        let button = try #require(permission.actionButtons.first)

        // Not decided: the request comes at the first pause, so the switch can be used.
        pane.viewWillAppear()
        #expect(toggle.isEnabled && toggle.state == .on)
        #expect(permission.valueText == "Not Asked" && !button.isHidden)

        // Turned off: dimmed, keeping its value; the button opens the app's page in Notifications.
        notifications = .refused
        services.permissions.check()
        #expect(!toggle.isEnabled && toggle.state == .on && permission.valueText == "Not Allowed")
        button.sendAction(button.action, to: button.target)
        #expect(record.opened == [.notifications] && record.asked.isEmpty)

        // Allowed, shown or not on the desktop: the switch can be used.
        for state: PermissionState in [.limited, .allowed] {
            notifications = state
            services.permissions.check()
            #expect(toggle.isEnabled && permission.valueText == "Allowed")
        }
    }

    /// In every pane, a row's note is under its title and ends before the row's control,
    /// which stands at the middle of the title's first line; and a pop-up button has no bezel.
    @Test func aNoteWrapsBeforeTheControlWhichIsOnTheTitlesLine() async throws {
        let directory = TemporaryFolder.current.appending(path: "GeneralSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "GeneralSettingsTests-\(UUID().uuidString)")))
        var system = SystemSources.test()
        system.permissions.state = { _ in .refused }
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        var checked: [String] = []
        for id in SettingsPage.ID.allCases {
            let (pane, window) = settingsPane(id, services: services, apps: AppCatalog())
            defer { window.close() }
            await pane.loaded()
            pane.viewWillAppear()
            pane.view.layoutSubtreeIfNeeded()
            for row in pane.rowViews {
                #expect(row.popUp == nil || row.popUp is SettingsPopUpButton, "\(row.row.id)")
                guard let controls = row.controls else { continue }
                let title = row.titleFrame, note = row.noteFrame, control = controls.frame
                // The control is at the middle of the title's first line, inside the row.
                let firstLineMiddle = row.isFlipped ? title.minY + 8 : title.maxY - 8
                #expect(abs(control.midY - firstLineMiddle) <= 1, "\(row.row.id)")
                #expect(row.bounds.insetBy(dx: 0, dy: 5).contains(control), "\(row.row.id)")
                // A button is as wide as its title, not as the row.
                if let button = row.button { #expect(button.frame.width <= button.intrinsicContentSize.width + 1, "\(row.row.id)") }
                #expect(title.maxX <= control.minX - 8 + 0.5, "\(row.row.id)")
                guard note != .zero else { continue }
                checked.append(row.row.id)
                #expect(note.maxX <= control.minX - 8 + 0.5 && abs(note.minX - title.minX) <= 0.5, "\(row.row.id)")
                let gap = row.isFlipped ? note.minY - title.maxY : title.minY - note.maxY
                #expect(gap >= 0 && gap <= 4, "\(row.row.id)")
            }
        }
        #expect(Set(["general.storage.retention", "general.agents", "general.agentCommand", "audio.permissions.microphone"]).isSubset(of: Set(checked)), "\(checked)")
    }
}
