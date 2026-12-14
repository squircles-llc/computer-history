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

    /// The timeline's look is chosen between two pictures that fill the row side by side.
    /// The chosen one follows the setting, which the timeline's own command also changes.
    @Test func theTimelinesLookIsChosenBetweenTwoPictures() async throws {
        let directory = TemporaryFolder.current.appending(path: "GeneralSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "GeneralSettingsTests-\(UUID().uuidString)")))
        var system = SystemSources.test()
        system.motion.reducesMotion = { false }
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let (pane, window) = settingsPane(.general, services: services, apps: AppCatalog())
        defer { window.close() }
        pane.viewWillAppear()
        pane.view.layoutSubtreeIfNeeded()
        let row = try #require(pane.rowView("general.cinemaMode"))
        let choice = try #require(row.pictures)
        #expect(row.titleText == "Timeline" && row.noteText == "Press Control-Option-T in the timeline to switch.")
        #expect(choice.accessibilityRole() == .radioGroup && choice.accessibilityLabel() == "Timeline")
        #expect(choice.options.map { $0.accessibilityLabel() } == ["Full Screen", "Cinema Mode"])
        #expect(choice.options.map { $0.accessibilityIdentifier() } == ["general.cinemaMode.fullScreen", "general.cinemaMode.cinema"])
        #expect(choice.options.allSatisfy { $0.accessibilityRole() == .radioButton })
        #expect(choice.selectedIndex == 0 && choice.options.map { $0.accessibilityValue() as? Int } == [1, 0])

        // Side by side across the row, with the row's own space around and between them.
        let frames = choice.options.map { row.convert($0.pictureFrame, from: $0) }
        #expect(abs(frames[0].minX - SettingsRowView.inset) <= 0.5 && abs(frames[1].maxX - (row.bounds.width - SettingsRowView.inset)) <= 0.5)
        #expect(abs(frames[1].minX - frames[0].maxX - SettingsRowView.inset) <= 0.5 && abs(frames[0].width - frames[1].width) <= 0.5)
        #expect(abs(frames[0].minY - frames[1].minY) <= 0.5 && abs(frames[0].width / frames[0].height - PreviewDesktop.size.width / PreviewDesktop.size.height) < 0.01)
        #expect(row.noteFrame.maxX <= row.bounds.width - SettingsRowView.inset + 0.5)

        // The pictures are the timeline itself at one moment, and never move or take a click.
        let timelines = choice.options.compactMap { $0.descendants(ofType: PreviewTimeline.self).first }
        #expect(timelines.count == 2 && timelines.allSatisfy { !$0.isAnimating && $0.frame.size == PreviewDesktop.size })
        #expect(timelines[0].screen == timelines[0].bounds)
        let screen = timelines[1].screen, strip = try #require(timelines[1].descendants(ofType: TimelineTrackView.self).first)
        #expect(timelines[1].bounds.insetBy(dx: 1, dy: 1).contains(screen) && screen.minY > strip.frame.maxY + 30)
        #expect(abs(screen.midX - timelines[1].bounds.midX) <= 0.5 && abs(screen.width / screen.height - PreviewDesktop.size.width / PreviewDesktop.size.height) < 0.01)
        for option in choice.options {
            #expect(option.hitTest(option.convert(NSPoint(x: option.bounds.midX, y: option.bounds.midY), to: option.superview)) === option)
        }

        choice.options[1].performClick(nil)
        #expect(preferences.isCinemaModeEnabled && choice.selectedIndex == 1)
        // A press on the chosen picture leaves it chosen.
        choice.options[1].performClick(nil)
        #expect(preferences.isCinemaModeEnabled && choice.selectedIndex == 1)
        choice.options[0].performClick(nil)
        #expect(!preferences.isCinemaModeEnabled && choice.selectedIndex == 0)
        // The timeline's command changed it while Settings was open.
        preferences.isCinemaModeEnabled = true
        row.refresh()
        #expect(choice.selectedIndex == 1)

        let catalog = SettingsCatalog(services: services, apps: AppCatalog())
        let index = SettingsSearchIndex(entries: catalog.entries, locale: catalog.strings.locale)
        for query in ["cinema", "full screen", "timeline"] {
            #expect(index.results(for: query).contains { $0.destination.row == "general.cinemaMode" }, "\(query)")
        }
        #expect(index.results(for: "cinema").first?.title == "Cinema Mode")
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
