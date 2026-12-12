import AppKit
import Testing
@testable import App

/// Settings, General: the switch for the suggestion to record audio, and the apps answered
/// "Don’t Suggest" for, which are selected and removed.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct AudioSuggestionSettingsTests {
    private func makePane(clock: TestClock = TestClock()) async throws -> (pane: SettingsPageViewController, window: NSWindow, preferences: Preferences, catalog: SettingsCatalog) {
        let directory = TemporaryFolder.current.appending(path: "AudioSuggestionSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "AudioSuggestionSettingsTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test(clock: clock))
        let apps = AppCatalog()
        let (pane, window) = settingsPane(.general, services: services, apps: apps)
        await pane.loaded()
        return (pane, window, preferences, SettingsCatalog(services: services, apps: apps))
    }

    private func key(_ character: Int, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let characters = String(UnicodeScalar(UInt32(character))!)
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    @Test func selectedAppsAreRemovedByTheButtonTheDeleteKeyAndTheDeleteCommand() async throws {
        let (pane, window, preferences, _) = try await makePane()
        defer { window.close() }
        let list = try #require(pane.groupViews.compactMap(\.removable).first)
        let table = list.tableView
        // Empty, the list says so and its buttons are dimmed.
        #expect(list.items.isEmpty && table.isHidden && !list.emptyLabel.isHidden && list.emptyLabel.stringValue == "No Apps")
        #expect(!list.removeButton.isEnabled && !list.removeAllButton.isEnabled)

        func fill() { preferences.audioNotSuggestedBundleIDs = ["com.example.b", "com.example.a", "com.example.d", "com.example.c"] }
        func listed() -> [String] { list.items.map { String($0.id.dropFirst("general.audioNotSuggested.com.example.".count)) } }
        fill()
        #expect(listed() == ["a", "b", "c", "d"] && table.numberOfRows == 4 && !table.isHidden && list.emptyLabel.isHidden)
        #expect(list.removeAllButton.isEnabled && !list.removeButton.isEnabled)
        #expect(table.allowsMultipleSelection && table.acceptsFirstResponder)
        pane.view.layoutSubtreeIfNeeded()
        #expect(table.frame.height == 4 * SettingsRowView.minimumHeight)

        // A press reaches the table through the row's views and selects the row. A test's
        // window is not key, where a table takes a press only with Command, as any window
        // behind another does; with Shift too, the press extends the selection.
        func click(row: Int, modifiers: NSEvent.ModifierFlags) throws {
            let rect = table.rect(ofRow: row)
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

        list.removeAllButton.performClick(nil)
        #expect(preferences.audioNotSuggestedBundleIDs.isEmpty && table.isHidden && !list.emptyLabel.isHidden)
    }

    @Test func theListIsDimmedAndKeptWhileSuggestionsAreOff() async throws {
        let (pane, window, preferences, _) = try await makePane()
        defer { window.close() }
        let list = try #require(pane.groupViews.compactMap(\.removable).first)
        let table = list.tableView
        let toggle = try #require(pane.rowView("general.audioSuggestion")?.toggle)
        #expect(toggle.state == .on)
        preferences.audioNotSuggestedBundleIDs = ["com.example.a", "com.example.b"]
        table.selectRowIndexes([0], byExtendingSelection: false)

        toggle.performClick(nil)
        #expect(!preferences.suggestsAudioRecording && list.items.count == 2)
        #expect(!table.isEnabled && table.selectedRowIndexes.isEmpty && table.alphaValue < 1)
        #expect(!list.removeButton.isEnabled && !list.removeAllButton.isEnabled)
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.keyDown(with: try key(NSDeleteCharacter, code: 51))
        #expect(preferences.audioNotSuggestedBundleIDs.count == 2)

        toggle.performClick(nil)
        #expect(table.isEnabled && table.alphaValue == 1 && list.removeAllButton.isEnabled)
    }

    @Test func theListIsNamedForAccessibilityAndItsAppsAreFound() async throws {
        let clock = TestClock()
        let (pane, window, preferences, catalog) = try await makePane(clock: clock)
        defer { window.close() }
        preferences.audioNotSuggestedBundleIDs = ["com.example.a", "com.example.b"]
        let list = try #require(pane.groupViews.compactMap(\.removable).first)
        let table = list.tableView
        pane.view.layoutSubtreeIfNeeded()
        #expect(table.accessibilityLabel() == "Don’t Suggest For")
        #expect(list.removeButton.title == "Remove" && list.removeAllButton.title == "Remove All")
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? SettingsListCellView)
        #expect(cell.textField?.stringValue == "com.example.a" && cell.imageView?.image != nil)
        #expect(cell.imageView?.frame.size == NSSize(width: ExcludedApplicationsList.iconPoints, height: ExcludedApplicationsList.iconPoints))
        // The last row has no line under it: the buttons' bar has its own.
        #expect(cell.showsSeparator)
        #expect((table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? SettingsListCellView)?.showsSeparator == false)

        // Search finds each app, in its group, and the pane shows its row.
        let entries = await catalog.loadedEntries()
        let entry = try #require(entries.first { $0.destination.row == "general.audioNotSuggested.com.example.b" })
        #expect(entry.title == "com.example.b" && entry.place == ["General", "Don’t Suggest For"])
        await pane.reveal("general.audioNotSuggested.com.example.b")
        #expect(list.row(withID: "general.audioNotSuggested.com.example.b") == 1)
        // The row is marked, for a second.
        let found = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: false) as? SettingsListCellView)
        #expect(found.isMarked && !cell.isMarked)
        await clock.advance(by: .seconds(1))
        while found.isMarked { await Task.yield() }
    }
}
