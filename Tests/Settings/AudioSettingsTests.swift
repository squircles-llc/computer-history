import AppKit
import Testing
@testable import App

/// Settings, Audio: the switch for the suggestion to record audio, and the apps answered
/// "Don’t Suggest" for, which are selected and removed.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct AudioSettingsTests {
    private let apps = AppCatalog()

    private func makePane(clock: TestClock = TestClock()) async throws -> (pane: SettingsPageViewController, window: NSWindow, services: AppServices, catalog: SettingsCatalog) {
        let directory = TemporaryFolder.current.appending(path: "AudioSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "AudioSettingsTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test(clock: clock))
        // The list is a page of Audio, opened by its row.
        let (pane, window) = try settingsSubpage(.audioNotSuggested, services: services, apps: apps)
        await pane.loaded()
        return (pane, window, services, SettingsCatalog(services: services, apps: apps))
    }

    private func key(_ character: Int, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let characters = String(UnicodeScalar(UInt32(character))!)
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    @Test func selectedAppsAreRemovedByTheButtonTheDeleteKeyAndTheDeleteCommand() async throws {
        let (pane, window, services, _) = try await makePane()
        let preferences = services.preferences
        defer { window.close() }
        let list = try #require(pane.groupViews.compactMap(\.apps).first)
        let table = list.tableView
        // Empty, the list says so; "+" can be pressed and "−" cannot.
        #expect(list.table.applications.isEmpty && table.isHidden && !list.placeholder.isHidden && list.placeholder.text == "No Apps")
        #expect(list.addButton.isEnabled && !list.removeButton.isEnabled && !list.addButton.isHiddenOrHasHiddenAncestor)
        // The line is at the middle of the space of one row, over the line of buttons, and the two are all the list holds.
        pane.view.layoutSubtreeIfNeeded()
        let plate = list.view
        #expect(plate.frame.height == SettingsRowView.minimumHeight + SettingsAppList.barHeight)
        let line = plate.convert(list.placeholder.bounds, from: list.placeholder)
        #expect(line.width == plate.bounds.width && line.height == SettingsRowView.minimumHeight && abs((plate.isFlipped ? line.minY : plate.bounds.maxY - line.maxY)) <= 0.5)
        // The buttons are at the leading edge, "+" then "−", as under a list of System Settings.
        func place(_ button: NSButton) -> NSRect { plate.convert(button.alignmentRect(forFrame: button.frame), from: button.superview) }
        let add = place(list.addButton), remove = place(list.removeButton)
        #expect(add.minX >= 0 && add.minX <= SettingsRowView.inset && remove.minX == add.maxX && add.midY == remove.midY && add.size == remove.size && !add.intersects(line))
        let words = list.placeholder.textFrame
        #expect(abs(words.midY - list.placeholder.bounds.midY) <= 0.5 && abs(words.midX - list.placeholder.bounds.midX) <= 0.5)
        #expect(words.minX >= SettingsRowView.inset && words.maxX <= list.placeholder.bounds.maxX - SettingsRowView.inset)
        #expect(words.minY >= 8 && words.height < SettingsRowView.minimumHeight - 16)

        func fill() { preferences.audioNotSuggestedBundleIDs = ["com.example.b", "com.example.a", "com.example.d", "com.example.c"] }
        func listed() -> [String] { list.table.applications.map { String($0.bundleID.dropFirst("com.example.".count)) } }
        fill()
        #expect(listed() == ["a", "b", "c", "d"] && table.numberOfRows == 4 && !table.isHidden && list.placeholder.isHidden)
        #expect(list.addButton.isEnabled && !list.removeButton.isEnabled)
        #expect(table.allowsMultipleSelection && table.acceptsFirstResponder)
        pane.view.layoutSubtreeIfNeeded()
        #expect(table.frame.height == 4 * SettingsRowView.minimumHeight)

        // A press reaches the table through the row's views and selects the row. A test's
        // window is not key, where a table takes a press only with Command, as any window
        // behind another does; with Shift too, the press extends the selection.
        func click(row: Int, modifiers: NSEvent.ModifierFlags) throws {
            let rect = table.rect(ofRow: row)
            // The pane's illustrations put the list below the window's first screenful: a person scrolls to it first.
            table.scrollToVisible(rect)
            let location = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                ))
            }
            let hit = try #require(window.contentView?.superview?.hitTest(location))
            #expect(hit.isDescendant(of: table))
            // The table follows the button in a loop of its own, which reads the release from the queue.
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            hit.mouseDown(with: try event(.leftMouseDown))
        }
        try click(row: 1, modifiers: .command)
        #expect(table.selectedRowIndexes == [1] && list.removeButton.isEnabled)
        try click(row: 3, modifiers: [.command, .shift])
        #expect(table.selectedRowIndexes == [1, 2, 3])

        // Remove takes the selected rows out, several at once.
        table.selectRowIndexes([0, 2], byExtendingSelection: false)
        #expect(list.removeButton.isEnabled)
        list.removeButton.performClick(nil)
        #expect(preferences.audioNotSuggestedBundleIDs == ["com.example.b", "com.example.d"] && listed() == ["b", "d"])
        #expect(table.selectedRowIndexes.isEmpty && !list.removeButton.isEnabled)

        // So do Delete, Forward Delete and Command-Delete; another key does not.
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.keyDown(with: try key(NSDeleteCharacter, code: 51))
        #expect(listed() == ["d"])
        fill()
        // A row that stays keeps its selection when the list changes.
        table.selectRowIndexes([1, 3], byExtendingSelection: false)
        preferences.audioNotSuggestedBundleIDs.remove("com.example.a")
        #expect(listed() == ["b", "c", "d"] && table.selectedRowIndexes == [0, 2])
        table.keyDown(with: try key(NSDeleteCharacter, code: 51, modifiers: .command))
        #expect(listed() == ["c"])
        fill()
        table.selectRowIndexes([3], byExtendingSelection: false)
        table.keyDown(with: try key(NSDeleteFunctionKey, code: 117))
        #expect(listed() == ["a", "b", "c"])
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.keyDown(with: try key(NSDeleteCharacter, code: 51, modifiers: .option))
        #expect(listed() == ["a", "b", "c"])

        // The Edit menu's Delete is offered while rows are selected, and removes them.
        let delete = NSMenuItem(title: "Delete", action: NSSelectorFromString("delete:"), keyEquivalent: "")
        #expect(table.validateUserInterfaceItem(delete))
        #expect(table.tryToPerform(NSSelectorFromString("delete:"), with: nil))
        #expect(listed() == ["b", "c"] && !table.validateUserInterfaceItem(delete))

        // With nothing selected the key changes nothing.
        table.keyDown(with: try key(NSDeleteCharacter, code: 51))
        #expect(listed() == ["b", "c"])

        table.selectAll(nil)
        list.removeButton.performClick(nil)
        #expect(preferences.audioNotSuggestedBundleIDs.isEmpty && table.isHidden && !list.placeholder.isHidden && !list.removeButton.isEnabled)
    }

    @Test func theListIsDimmedAndKeptWhileSuggestionsAreOff() async throws {
        let (pane, window, services, _) = try await makePane()
        let preferences = services.preferences
        defer { window.close() }
        let list = try #require(pane.groupViews.compactMap(\.apps).first)
        let table = list.tableView
        let (audio, audioWindow) = settingsPane(.audio, services: services, apps: apps)
        defer { audioWindow.close() }
        let toggle = try #require(audio.rowView("audio.suggestion")?.toggle)
        let row = try #require(audio.rowView("audio.notSuggested"))
        #expect(toggle.state == .on && row.row.isEnabled())
        preferences.audioNotSuggestedBundleIDs = ["com.example.a", "com.example.b"]
        table.selectRowIndexes([0], byExtendingSelection: false)

        toggle.performClick(nil)
        #expect(!preferences.suggestsAudioRecording && list.table.applications.count == 2)
        // The row that opens the list is dimmed with the switch, and opens nothing.
        #expect(!row.row.isEnabled() && row.titleColor == .disabledControlTextColor && !row.accessibilityPerformPress())
        #expect(!table.isEnabled && table.selectedRowIndexes.isEmpty && table.alphaValue < 1)
        #expect(!list.removeButton.isEnabled && !list.addButton.isEnabled)
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.keyDown(with: try key(NSDeleteCharacter, code: 51))
        #expect(preferences.audioNotSuggestedBundleIDs.count == 2)

        toggle.performClick(nil)
        #expect(table.isEnabled && table.alphaValue == 1 && list.addButton.isEnabled)
    }

    @Test(arguments: [false, true]) func dimmingTheListClosesTheSheetAndBlocksUndoAndRedo(redo: Bool) async throws {
        let (pane, window, services, _) = try await makePane()
        defer { window.close() }
        let list = try #require(pane.groupViews.compactMap(\.apps).first)
        let preferences = services.preferences
        preferences.audioNotSuggestedBundleIDs = ["com.example.notes"]
        let undo = try #require(list.tableView.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        list.tableView.selectRowIndexes([0], byExtendingSelection: false)
        list.removeButton.performClick(nil)
        undo.endUndoGrouping()
        if redo { undo.undo() }
        let before = preferences.audioNotSuggestedBundleIDs
        var sources = SystemSources.test().applications
        sources.applicationAt = { _ in .init(bundleID: "com.example.another", name: "Another") }
        await apps.restore(from: services.library, sources: sources)
        list.present = { _, _ in }
        list.add(selecting: nil)
        let sheet = try #require(list.sheet)
        preferences.suggestsAudioRecording = false
        #expect(list.sheet == nil)
        if redo { undo.redo() } else { undo.undo() }
        sheet.addApplications(at: [TemporaryFolder.current.appending(path: "Another.app")])
        #expect(preferences.audioNotSuggestedBundleIDs == before)
    }

    @Test func theListIsNamedForAccessibilityAndItsAppsAreFound() async throws {
        let clock = TestClock()
        let (pane, window, services, catalog) = try await makePane(clock: clock)
        let preferences = services.preferences
        defer { window.close() }
        preferences.audioNotSuggestedBundleIDs = ["com.example.a", "com.example.b"]
        let list = try #require(pane.groupViews.compactMap(\.apps).first)
        let table = list.tableView
        pane.view.layoutSubtreeIfNeeded()
        #expect(table.accessibilityLabel() == "Don’t Suggest Recording For")
        #expect(list.addButton.accessibilityLabel() == "Add" && list.removeButton.accessibilityLabel() == "Remove")
        // The icons are drawn away from the main thread, and come to the rows once drawn.
        _ = table.view(atColumn: 0, row: 0, makeIfNecessary: true)
        await apps.settled()
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? SettingsListCellView)
        #expect(cell.textField?.stringValue == "com.example.a" && cell.imageView?.image != nil)
        #expect(cell.imageView?.frame.size == NSSize(width: SettingsAppTable.iconPoints, height: SettingsAppTable.iconPoints))
        // The last row has no line under it: the buttons' bar has its own.
        #expect(cell.showsSeparator)
        #expect((table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? SettingsListCellView)?.showsSeparator == false)

        // Search finds each app, in its group, and the pane shows its row.
        let entries = await catalog.loadedEntries()
        let entry = try #require(entries.first { $0.destination.row == "audio.notSuggested.com.example.b" })
        #expect(entry.title == "com.example.b" && entry.place == ["Audio", "Don’t Suggest Recording For"])
        await pane.reveal("audio.notSuggested.com.example.b")
        #expect(list.row(withID: "audio.notSuggested.com.example.b") == 1)
        // The row is marked, for a second.
        let found = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: false) as? SettingsListCellView)
        #expect(found.isMarked && !cell.isMarked)
        await clock.advance(by: .seconds(1))
        while found.isMarked { await Task.yield() }
    }

    @Test func thePaneHoldsEverythingAboutAudioAndGeneralNothingOfIt() async throws {
        let (list, listWindow, services, catalog) = try await makePane()
        listWindow.close()
        let (pane, window) = settingsPane(.audio, services: services, apps: apps)
        defer { window.close() }
        #expect(catalog.pages.map(\.id) == [.general, .search, .shortcuts, .screen, .appsAndWindows, .audio, .keyboardAndClicks, .clipboard, .nowPlaying, .otherDevices, .about])
        #expect(catalog.page(.audio).title == "Audio" && catalog.page(.audio).symbolName == "waveform" && catalog.page(.audio).section == .recording)
        #expect(pane.groupViews.map(\.group.id) == ["audio.about", "audio.switch", "audio.suggestion", "audio.permissions"])
        #expect(pane.rowViews.map(\.row.id) == ["audio.about", "audio.recording", "audio.suggestion", "audio.suggestion.notifications", "audio.notSuggested", "audio.permissions.microphone", "audio.permissions.systemSound"])
        for group in catalog.page(.general).groups {
            guard case .rows(let rows) = group.content else { continue }
            #expect(!rows.contains { $0.id.localizedCaseInsensitiveContains("audio") } && group.title != "Audio")
        }

        // The switch is the menu's Audio Recording, by the same name; the first line says what it is.
        let recording = try #require(pane.rowView("audio.recording"))
        let toggle = try #require(recording.toggle)
        #expect(recording.row.title == "Audio Recording" && toggle.state == (services.preferences.audioRecording.isOn ? .on : .off))
        services.preferences.audioRecording = .on
        #expect(toggle.state == .on)
        toggle.state = .off
        toggle.sendAction(toggle.action, to: toggle.target)
        #expect(services.preferences.audioRecording == .off)

        // The switch, its permission and the row that opens its list are one group under one
        // title, with the sentence on the law under it; the list is a page with its own description.
        pane.view.layoutSubtreeIfNeeded()
        let suggestion = try #require(pane.groupViews.first { $0.group.id == "audio.suggestion" })
        #expect(suggestion.group.title == "Recording Suggestions" && suggestion.descriptionLabel == nil && suggestion.apps == nil)
        let switchRow = try #require(suggestion.rowViews.first)
        #expect(switchRow.row.id == "audio.suggestion" && switchRow.noteText.isEmpty)
        let opener = try #require(suggestion.rowViews.last)
        #expect(opener.row.id == "audio.notSuggested" && opener.row.title == "Don’t Suggest Recording For" && opener.chevron != nil)
        if case .subpage(let subpage, _) = opener.row.control { #expect(subpage == .audioNotSuggested) } else { Issue.record("The row opens no page.") }
        #expect(catalog.page(.audioNotSuggested)?.title == "Don’t Suggest Recording For")
        #expect(list.groupViews.first?.descriptionLabel?.stringValue == "\(LocalizedText.appName) doesn’t suggest recording audio when these apps use the microphone.")
        #expect(suggestion.footerLabel?.stringValue == "Follow the laws on recording other people where you and they are.")
        #expect((suggestion.footerLabel?.frame.maxY ?? .infinity) <= suggestion.plate.frame.minY - 8 + 0.5)

        // The permissions for sound are on this page, and search finds them here.
        let microphone = try #require(pane.rowView("audio.permissions.microphone"))
        #expect(microphone.row.title == Permission.microphone.settingsPlace && microphone.valueText == "Allowed" && microphone.actionButtons.allSatisfy(\.isHidden))
        let entries = catalog.entries
        #expect(entries.contains { $0.destination == SettingsDestination(.audio, row: "audio.permissions.microphone") })
        #expect(entries.first { $0.destination.row == "audio.suggestion" }?.title == "Audio Recording Suggestions")
    }
}
