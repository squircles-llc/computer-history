import AppKit
import Testing
@testable import App

/// Settings, General.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct GeneralSettingsTests {
    /// The reminder's switch is dimmed while notifications are turned off, keeping its value;
    /// the Notifications row under it, in the same group, says the state and has the button
    /// that allows them.
    @Test func theReminderAndAudioSuggestionAreDimmedWhileNotificationsAreOff() async throws {
        @MainActor final class Record { var asked: [Permission] = []; var opened: [Permission] = [] }
        let record = Record()
        let decisions = TestPermissions()
        decisions[.notifications] = .notDecided
        var system = SystemSources.test()
        system.permissions.state = { decisions[$0] }
        system.permissions.ask = { record.asked.append($0) }
        system.permissions.openSettings = { record.opened.append($0) }
        let directory = TemporaryFolder.current.appending(path: "GeneralSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "GeneralSettingsTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let (pane, window) = settingsPane(.general, services: services)
        let (audio, audioWindow) = settingsPane(.audio, services: services)
        defer { window.close(); audioWindow.close() }
        preferences.suggestsAudioRecording = true
        let suggestion = try #require(audio.rowView("audio.suggestion")?.toggle)
        let notificationsRow = try #require(audio.rowView("audio.suggestion.notifications"))
        let row = try #require(pane.rowView("general.reminder"))
        let toggle = try #require(row.toggle)
        let place = try #require(SettingsCatalog.destination(of: .notifications).row)
        let group = try #require(pane.groupViews.first { $0.rowViews.contains { $0 === row } })
        let permission = try #require(group.rowViews.first { $0.row.id == place })
        let button = try #require(permission.actionButtons.first)

        let (listPane, listWindow) = try settingsSubpage(.audioNotSuggested, services: services)
        defer { listWindow.close() }
        let list = try #require(listPane.groupViews.compactMap(\.apps).first)

        // Not decided: the request comes at the first pause, so the switch can be used.
        pane.viewWillAppear()
        #expect(toggle.isEnabled && toggle.state == .on && suggestion.isEnabled && list.addButton.isEnabled)
        #expect(permission.valueText == "Not Asked" && !button.isHidden)
        // Turned on while not decided, a switch has the system ask at once; turned off, it does not.
        toggle.performClick(nil)
        #expect(!preferences.remindsWhenPaused && record.asked.isEmpty)
        toggle.performClick(nil)
        // Asks made while one is in flight share it, so each switch is turned once the one before has been answered.
        while record.asked.count < 1 { await Task.yield() }
        await services.permissions.settle()
        suggestion.performClick(nil)
        suggestion.performClick(nil)
        while record.asked.count < 2 { await Task.yield() }
        #expect(preferences.remindsWhenPaused && preferences.suggestsAudioRecording && record.asked == [.notifications, .notifications])
        record.asked = []

        // Turned off: dimmed, keeping its value; the button opens the app's page in Notifications.
        decisions[.notifications] = .refused
        await services.permissions.check().value
        #expect(!toggle.isEnabled && toggle.state == .on && permission.valueText == "Not Allowed")
        // Its words are dimmed with it, as a switch that is on changes little when dimmed.
        #expect(row.titleColor == .disabledControlTextColor)
        button.sendAction(button.action, to: button.target)
        #expect(!suggestion.isEnabled && suggestion.state == .on && preferences.suggestsAudioRecording)
        // The list of apps not suggested for belongs to the switch, and is dimmed with it.
        #expect(!list.addButton.isEnabled && !list.tableView.isEnabled)
        #expect(notificationsRow.noteText == permission.noteText && notificationsRow.valueText == "Not Allowed")
        let allow = try #require(notificationsRow.actionButtons.first)
        allow.sendAction(allow.action, to: allow.target)
        while record.opened.count < 2 { await Task.yield() }
        #expect(record.opened == [.notifications, .notifications] && record.asked.isEmpty)

        // Allowed, shown or not on the desktop: the switch can be used.
        for state: PermissionState in [.limited, .allowed] {
            decisions[.notifications] = state
            await services.permissions.check().value
            #expect(toggle.isEnabled && suggestion.isEnabled && list.addButton.isEnabled && permission.valueText == "Allowed")
            #expect(row.titleColor == .labelColor)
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
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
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
