import AppKit
import Testing
@testable import App

/// Settings, Excluded Apps: the list of excluded apps, and the sheet that adds apps to it.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ExcludeAppsTests {
    private let apps = AppCatalog()

    /// The pane on a Mac with these apps installed, one of them running, and bundles at two places.
    private func makePane(installed names: [String] = ["Notes", "Café Noté", "Calendar", "Mail"], clock: TestClock = TestClock()) async throws -> (pane: SettingsPageViewController, window: NSWindow, preferences: Preferences, list: SettingsAppList, catalog: SettingsCatalog) {
        let directory = TemporaryFolder.current.appending(path: "ExcludeAppsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        var system = SystemSources.test(clock: clock)
        let installed = names.map(Self.application)
        system.applications.installedApplications = { installed }
        system.applications.runningApplications = { [Self.application("Notes"), Self.application("Running Only")] }
        system.applications.applicationAt = { $0.lastPathComponent == "Elsewhere.app" ? .init(bundleID: "com.example.elsewhere", name: "Elsewhere") : nil }
        // The system knows the names of the installed apps and of the one in a bundle elsewhere.
        let known = Dictionary(uniqueKeysWithValues: (installed + [.init(bundleID: "com.example.elsewhere", name: "Elsewhere")]).map { ($0.bundleID, $0.name) })
        system.applications.installed = { known[$0].map { AppCatalog.SystemApplication(name: $0, icon: NSImage(size: NSSize(width: 32, height: 32)), defaultIcon: nil) } }
        await apps.restore(from: library, sources: system.applications)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ExcludeAppsTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let (pane, window) = settingsPane(.excludedApps, services: services, apps: apps)
        await pane.loaded()
        return (pane, window, preferences, try #require(pane.groupViews.compactMap(\.apps).first), SettingsCatalog(services: services, apps: apps))
    }

    private nonisolated static func application(_ name: String) -> AppCatalog.Application {
        .init(bundleID: "com.example." + name.lowercased().replacing(" ", with: "-"), name: name)
    }

    private func sheet(of list: SettingsAppList) async throws -> SettingsAddAppsViewController {
        // A unit test shows nothing: the sheet is made and worked without its window.
        list.present = { _, _ in }
        list.addButton.performClick(nil)
        let sheet = try #require(list.sheet)
        await sheet.loaded()
        return sheet
    }

    private func type(_ words: String, into sheet: SettingsAddAppsViewController) {
        sheet.searchField.stringValue = words
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sheet.searchField))
    }

    @Test func thePaneListsOnlyTheExcludedAppsUnderWhatTheListIsFor() async throws {
        let (pane, window, preferences, list, _) = try await makePane()
        defer { window.close() }
        pane.view.layoutSubtreeIfNeeded()
        // What the list is for stands over the list; the pane's title is the list's.
        let group = try #require(pane.groupViews.first { $0.group.id == "excludedApps.list" })
        let description = try #require(group.descriptionLabel)
        #expect(pane.page.title == "Excluded Apps" && group.group.title == nil && list.tableView.accessibilityLabel() == "Excluded Apps")
        #expect(description.stringValue.hasSuffix("leaves these apps out of everything it records: their windows, their sound, and what you do in them. While one of them uses the microphone, the microphone isn’t recorded. What was recorded before you added an app is kept."))
        #expect(description.frame.minY >= group.plate.frame.maxY + 8 - 0.5 && group.footerLabel == nil)
        // With nothing excluded the list says so, at the middle of the space of one row.
        #expect(list.tableView.isHidden && list.placeholder.text == "No Apps" && !list.placeholder.isHidden && !list.removeButton.isEnabled)
        let words = list.placeholder.textFrame
        #expect(abs(words.midY - list.placeholder.bounds.midY) <= 0.5 && abs(words.midX - list.placeholder.bounds.midX) <= 0.5)

        // The excluded apps, by name; an app that is no longer installed keeps its row.
        preferences.excludedBundleIDs = ["com.example.mail", "com.example.calendar", "com.example.gone"]
        #expect(list.table.applications.map(\.name) == ["Calendar", "com.example.gone", "Mail"])
        #expect(list.tableView.allowsMultipleSelection && list.tableView.numberOfRows == 3 && list.placeholder.isHidden)
        // "−" takes the selected apps off the list, several at once.
        list.tableView.selectRowIndexes([0, 1], byExtendingSelection: false)
        #expect(list.removeButton.isEnabled)
        list.removeButton.performClick(nil)
        #expect(preferences.excludedBundleIDs == ["com.example.mail"] && !list.removeButton.isEnabled)
    }

    @Test func theSheetListsEveryOtherAppAndAddsTheSelectedOnes() async throws {
        let (_, window, preferences, list, _) = try await makePane()
        defer { window.close() }
        preferences.excludedBundleIDs = ["com.example.mail"]
        let sheet = try await sheet(of: list)
        let table = sheet.table.tableView
        // Installed and running apps, each once, by name, without those already excluded.
        #expect(sheet.table.applications.map(\.name) == ["Café Noté", "Calendar", "Notes", "Running Only"])
        #expect(table.allowsMultipleSelection && table.allowsTypeSelect && !sheet.addButton.isEnabled)
        #expect(sheet.addButton.keyEquivalent == "\r" && sheet.cancelButton.keyEquivalent == "\u{1b}")
        #expect(sheet.table.tableView(table, typeSelectStringFor: nil, row: 2) == "Notes")

        // The field keeps what its words match, as the window's search matches.
        type("cafe", into: sheet)
        #expect(sheet.table.applications.map(\.name) == ["Café Noté"] && sheet.noResults.isHidden)
        type("calender", into: sheet)
        #expect(sheet.table.applications.map(\.name) == ["Calendar"])
        type("zzz", into: sheet)
        #expect(sheet.table.applications.isEmpty && !sheet.noResults.isHidden && sheet.noResults.text == "No Results")
        type("", into: sheet)
        #expect(sheet.table.applications.count == 4)

        // Several apps are selected and added together; they are selected in the pane's list.
        table.selectRowIndexes([0, 2], byExtendingSelection: false)
        #expect(sheet.addButton.isEnabled)
        sheet.addButton.performClick(nil)
        #expect(preferences.excludedBundleIDs == ["com.example.mail", "com.example.café-noté", "com.example.notes"])
        #expect(list.sheet == nil && list.table.applications.map(\.name) == ["Café Noté", "Mail", "Notes"] && list.tableView.selectedRowIndexes == [0, 2])
    }

    @Test func cancelAddsNothingAndTheSheetLeavesOutThisApp() async throws {
        let (_, window, preferences, list, _) = try await makePane(installed: ["Notes", "Mail"])
        defer { window.close() }
        let sheet = try await sheet(of: list)
        sheet.table.tableView.selectRowIndexes([0], byExtendingSelection: false)
        sheet.cancelButton.performClick(nil)
        #expect(preferences.excludedBundleIDs.isEmpty && list.sheet == nil)
        // A second press of "+" while a sheet is open opens no second one.
        let first = try await self.sheet(of: list)
        list.addButton.performClick(nil)
        #expect(list.sheet === first)
        first.cancelButton.performClick(nil)
    }

    @Test func anAppThatIsNotListedIsAddedByItsBundle() async throws {
        let (_, window, preferences, list, _) = try await makePane()
        defer { window.close() }
        let sheet = try await sheet(of: list)
        // A bundle without a bundle identifier is not added, and the sheet says which.
        #expect(SettingsAddAppsViewController.refusal(of: [], strings: .app) == nil)
        #expect(SettingsAddAppsViewController.refusal(of: ["Tool"], strings: .app) == "“Tool” can’t be added because no bundle identifier was found.")
        sheet.addApplications(at: [URL(fileURLWithPath: "/Volumes/Other/Elsewhere.app")])
        #expect(preferences.excludedBundleIDs == ["com.example.elsewhere"] && list.sheet == nil)
        #expect(list.table.applications.map(\.name) == ["Elsewhere"])
    }

    @Test func searchFindsAnExcludedAppAsItsRowAndAnotherAppAsTheList() async throws {
        let clock = TestClock()
        let (pane, window, preferences, list, catalog) = try await makePane(clock: clock)
        defer { window.close() }
        preferences.excludedBundleIDs = ["com.example.mail"]
        let entries = await catalog.loadedEntries()
        let index = SettingsSearchIndex(entries: entries, locale: catalog.strings.locale)
        #expect(index.results(for: "mail").map(\.destination) == [SettingsDestination(.excludedApps, row: "excludedApps.com.example.mail")])
        #expect(index.results(for: "calendar").map(\.destination) == [SettingsDestination(.excludedApps, row: "excludedApps.list")])
        #expect(entries.first { $0.title == "Calendar" }?.place == ["Excluded Apps"])
        await pane.reveal("excludedApps.com.example.mail")
        let cell = try #require(list.tableView.view(atColumn: 0, row: 0, makeIfNecessary: false) as? SettingsListCellView)
        #expect(cell.isMarked)
        await clock.advance(by: .seconds(1))
        while cell.isMarked { await Task.yield() }
        await pane.reveal("excludedApps.list")
    }
}
