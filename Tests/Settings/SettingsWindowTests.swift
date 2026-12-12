import AppKit
import Synchronization
import Testing
@testable import App

/// The Settings window: what it declares, what its search finds, the panes it makes, and
/// where Back and Forward lead.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SettingsWindowTests {
    private func makeServices(applications: [SettingsPage.Application] = [.init(bundleID: "com.example.notes", name: "Notes"), .init(bundleID: "com.example.cafe", name: "Café")]) async throws -> AppServices {
        let folder = TemporaryFolder.current.appending(path: "Settings-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")))
        var system = SystemSources.test()
        system.settings.applications = { applications }
        return AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SettingsWindowTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: system
        )
    }

    @Test func everyRowHasItsOwnIdentifierAndCanBeFound() async throws {
        let catalog = SettingsCatalog(services: try await makeServices())
        #expect(catalog.pages.map(\.id) == SettingsPage.ID.allCases)
        let entries = catalog.entries + (await catalog.loadedEntries())
        let destinations = entries.map(\.destination)
        #expect(Set(destinations).count == destinations.count)
        let index = SettingsSearchIndex(entries: entries, locale: catalog.strings.locale)
        for entry in entries {
            #expect(index.results(for: entry.title, limit: .max).contains { $0.destination == entry.destination }, "\(entry.title)")
        }
        // Every row declared is an entry, and every group has its own identifier.
        for page in catalog.pages {
            #expect(Set(page.groups.map(\.id)).count == page.groups.count)
            for group in page.groups {
                guard case .rows(let rows) = group.content else { continue }
                for row in rows where row.isSearchable { #expect(destinations.contains(SettingsDestination(page.id, row: row.id))) }
            }
        }
    }

    @Test func rowsFromDataAreFoundOnceTheyAreRead() async throws {
        let controller = SettingsWindowController(services: try await makeServices())
        defer { controller.close() }
        await controller.indexed()
        let index = controller.sidebar.index
        #expect(index.results(for: "cafe").map(\.destination) == [SettingsDestination(.screen, row: SettingsPage.applicationRowID("com.example.cafe"))])
        #expect(index.results(for: "microphone").first?.destination == SettingsDestination(.permissions, row: "permissions.\(Permission.microphone.rawValue)"))
        #expect(index.results(for: "shortcut").first?.destination == SettingsDestination(.shortcuts))
    }

    @Test func aPaneIsMadeWhenItIsFirstOpened() async throws {
        let controller = SettingsWindowController(services: try await makeServices())
        defer { controller.close() }
        #expect(controller.madePages == [.general])
        #expect(controller.window?.title == "General")
        controller.open(SettingsDestination(.storage))
        #expect(controller.madePages == [.general, .storage])
        #expect(controller.window?.title == "Storage")
        #expect(controller.sidebar.currentPage == .storage)
    }

    @Test func backAndForwardLeadThroughThePlacesOpened() async throws {
        let controller = SettingsWindowController(services: try await makeServices())
        defer { controller.close() }
        let back = NSMenuItem(title: "Back", action: #selector(SettingsWindowController.goBack(_:)), keyEquivalent: "[")
        let forward = NSMenuItem(title: "Forward", action: #selector(SettingsWindowController.goForward(_:)), keyEquivalent: "]")
        #expect(!controller.validateUserInterfaceItem(back) && !controller.validateUserInterfaceItem(forward))
        controller.open(SettingsDestination(.storage, row: "storage.retention"), title: "Retention Period")
        controller.open(SettingsDestination(.shortcuts))
        #expect(controller.validateUserInterfaceItem(back) && !controller.validateUserInterfaceItem(forward))
        controller.goBack(nil)
        #expect(controller.destination == SettingsDestination(.storage, row: "storage.retention"))
        #expect(controller.window?.title == "Storage")
        controller.goBack(nil)
        #expect(controller.destination == SettingsDestination(.general))
        #expect(!controller.validateUserInterfaceItem(back) && controller.validateUserInterfaceItem(forward))
        controller.goForward(nil)
        controller.goForward(nil)
        #expect(controller.destination == SettingsDestination(.shortcuts))
        // The menu's commands reach the window's controller through the responder chain.
        #expect(controller.window?.nextResponder === controller || controller.window?.windowController === controller)
    }

    @Test func theWordsTypedListWhatTheyFindAndReturnOpensIt() async throws {
        let controller = SettingsWindowController(services: try await makeServices())
        defer { controller.close() }
        await controller.indexed()
        let sidebar = controller.sidebar
        sidebar.loadViewIfNeeded()
        #expect(sidebar.results == nil)
        type("retntion", into: sidebar)
        #expect(sidebar.results?.map(\.title) == ["Retention Period"])
        let editor = NSTextView()
        #expect(sidebar.control(sidebar.searchField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(controller.destination == SettingsDestination(.storage, row: "storage.retention"))

        type("zzz", into: sidebar)
        #expect(sidebar.results?.isEmpty == true)
        // The list then says so in its one row, which is not a place to open.
        #expect(sidebar.tableView.numberOfRows == 1 && !sidebar.tableView(sidebar.tableView, shouldSelectRow: 0))
        type("", into: sidebar)
        #expect(sidebar.results == nil)
    }

    private func type(_ words: String, into sidebar: SettingsSidebarViewController) {
        sidebar.searchField.stringValue = words
        sidebar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sidebar.searchField))
    }

    /// The results of the search in the sidebar at its width, each row's frame and the
    /// frames of its title and place in the list's coordinates.
    private func resultFrames(for words: String, in controller: SettingsWindowController) throws -> [(row: NSRect, title: NSRect, place: NSRect?, line: CGFloat)] {
        let sidebar = controller.sidebar
        type(words, into: sidebar)
        let table = sidebar.tableView
        try #require(controller.window).layoutIfNeeded()
        #expect(abs(table.frame.width - SettingsWindowController.sidebarWidth) < 40)
        return try (0..<table.numberOfRows).map { row in
            let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SettingsSidebarCellView)
            cell.layoutSubtreeIfNeeded()
            let title = try #require(cell.textField)
            let place = cell.placeField
            let line = try #require(title.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)).height
            #expect(cell.bounds.insetBy(dx: -0.5, dy: -0.5).contains(title.convert(title.bounds, to: cell)), "\(title.stringValue)")
            return (table.rect(ofRow: row), title.convert(title.bounds, to: table), place.isHidden ? nil : place.convert(place.bounds, to: table), line)
        }
    }

    @Test(arguments: [false, true]) func aResultIsOneLineOfTitleAndOneOfPlaceAndNoRowCoversAnother(isRightToLeft: Bool) async throws {
        let long = "An Application Whose Name Goes On And On Far Past The Width Of Any Sidebar"
        let services = try await makeServices(applications: [.init(bundleID: "com.example.long", name: long), .init(bundleID: "com.example.notes", name: "Notes")])
        let strings: SettingsStrings = isRightToLeft ? .rightToLeft : .accented
        let controller = SettingsWindowController(services: services, strings: strings)
        defer { controller.close() }
        if isRightToLeft { controller.window?.contentView?.userInterfaceLayoutDirection = .rightToLeft }
        await controller.indexed()
        controller.sidebar.loadViewIfNeeded()
        // The name of a pane finds the pane and every row in it; the long name, its app.
        for words in [strings("Permissions"), strings("General"), strings("Storage"), "application", "e"] {
            let frames = try resultFrames(for: words, in: controller)
            #expect(!frames.isEmpty, "\(words)")
            for (index, frame) in frames.enumerated() {
                #expect(frame.title.height <= frame.line + 0.5, "\(words) \(index)")
                #expect(frame.row.insetBy(dx: -0.5, dy: -0.5).contains(frame.title))
                if let place = frame.place {
                    #expect(frame.row.insetBy(dx: -0.5, dy: -0.5).contains(place))
                    #expect(!place.insetBy(dx: 0, dy: 0.5).intersects(frame.title), "\(words) \(index)")
                }
                if index > 0 { #expect(frame.row.minY >= frames[index - 1].row.maxY - 0.5, "\(words) \(index)") }
            }
        }
    }

    @Test func noResultTitleIsASentenceACommandOrAPath() async throws {
        let catalog = SettingsCatalog(services: try await makeServices())
        for entry in catalog.entries + (await catalog.loadedEntries()) {
            #expect(!entry.title.hasSuffix(".") && !entry.title.contains("/"), "\(entry.title)")
            #expect(entry.title.split(separator: " ").count <= 5, "\(entry.title)")
        }
        let index = SettingsSearchIndex(entries: catalog.entries, locale: catalog.strings.locale)
        // A row whose label is a sentence or a value is found by its search title and by the label's words.
        #expect(index.results(for: "mcp server").first?.title == "MCP Server Command")
        #expect(index.results(for: "paused for an hour").first?.title == "Pause Reminder")
        #expect(index.results(for: "control option scroll").first?.title == "Open with Scroll")
        // What only informs is not a result; its pane is found by its words.
        #expect(index.results(for: "never leave this Mac").isEmpty)
        #expect(index.results(for: "cloud").map(\.destination) == [SettingsDestination(.screen)])
        #expect(index.results(for: AgentServer.command()).isEmpty)
    }

    @Test(arguments: [false, true]) func everyRowIsFoundByItsOwnWordsInAnotherLanguage(isRightToLeft: Bool) async throws {
        let strings: SettingsStrings = isRightToLeft ? .rightToLeft : .accented
        let catalog = SettingsCatalog(services: try await makeServices(), strings: strings)
        let entries = catalog.entries + (await catalog.loadedEntries())
        let index = SettingsSearchIndex(entries: entries, locale: strings.locale)
        for entry in entries {
            let results = index.results(for: entry.title, limit: .max)
            #expect(results.contains { $0.destination == entry.destination }, "\(entry.title)")
            // What a match marks is whole characters of the title shown.
            for result in results { for range in result.matches { #expect(!result.title[range].isEmpty) } }
            for keyword in entry.keywords.prefix(2) where !keyword.isEmpty {
                #expect(index.results(for: keyword, limit: .max).contains { $0.destination == entry.destination }, "\(keyword)")
            }
        }
        // The same words in English find nothing: nothing of the search is English underneath.
        #expect(index.results(for: "Retention Period").isEmpty)
        #expect(strings("No Results for “\("zzz")”") != "No Results for “zzz”")
    }

    @Test func everyWordOfSettingsIsInTheStringCatalog() async throws {
        let keys = Mutex<Set<String>>([])
        let strings = SettingsStrings(locale: Locale(identifier: "en")) { resource in
            keys.withLock { _ = $0.insert(resource.key) }
            return String(localized: resource)
        }
        let controller = SettingsWindowController(services: try await makeServices(), strings: strings)
        defer { controller.close() }
        await controller.indexed()
        controller.sidebar.loadViewIfNeeded()
        type("zzz", into: controller.sidebar)
        // The catalog as translators get it, beside the sources.
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources/Localizable.xcstrings")
        let catalog = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let table = try #require(catalog["strings"] as? [String: [String: Any]])
        let used = keys.withLock { $0 }
        #expect(used.count > 60)
        for key in used { #expect(table[key] != nil, "\(key)") }
        // Each row's search words tell the translator what they are.
        let words = table.filter { ($0.value["comment"] as? String)?.hasPrefix("Search words") == true }
        #expect(words.count >= 25 && words.keys.allSatisfy(used.contains))
    }

    @Test func aSwitchWritesItsPreferenceAndFollowsIt() async throws {
        let services = try await makeServices()
        let (pane, window) = settingsPane(.screen, services: services)
        defer { window.close() }
        await pane.loaded()
        let list = try #require(pane.groupViews.compactMap(\.applications).first)
        #expect(list.tableView.numberOfRows == 2)
        let shortcuts = settingsPane(.shortcuts, services: services)
        defer { shortcuts.window.close() }
        let scroll = try #require(shortcuts.pane.rowView("shortcuts.scroll")?.toggle)
        let before = services.preferences.opensWithScrollGesture
        scroll.performClick(nil)
        #expect(services.preferences.opensWithScrollGesture == !before)
        services.preferences.opensWithScrollGesture = before
        #expect((scroll.state == .on) == before)
    }

    private func type(_ words: String, intoList list: ExcludedApplicationsList) {
        list.searchField.stringValue = words
        list.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: list.searchField))
    }

    @Test func aLongListOfAppsHasASearchFieldThatKeepsWhatItsWordsMatch() async throws {
        let names = (0..<40).map { String(format: "App %02d", $0) } + ["Café Noté", "Calendar"]
        let services = try await makeServices(applications: names.map { .init(bundleID: "com.example." + $0.lowercased().replacing(" ", with: "-"), name: $0) })
        services.preferences.excludedBundleIDs = ["com.example.calendar", "com.example.app-30"]
        let (pane, window) = settingsPane(.screen, services: services)
        defer { window.close() }
        await pane.loaded()
        let list = try #require(pane.groupViews.compactMap(\.applications).first)
        #expect(!list.searchField.isHiddenOrHasHiddenAncestor)
        // The excluded apps come first, then the others, each by name.
        #expect(list.applications.prefix(4).map(\.name) == ["App 30", "Calendar", "App 00", "App 01"])
        #expect(list.tableView.numberOfRows == 42)

        type("cafe", intoList: list)
        #expect(list.applications.map(\.name) == ["Café Noté"])
        type("calender", intoList: list)
        #expect(list.applications.map(\.name) == ["Calendar"])
        type("note caf", intoList: list)
        #expect(list.applications.map(\.name) == ["Café Noté"])
        type("zzz", intoList: list)
        #expect(list.applications.isEmpty && list.tableView.isHidden)

        // A row looked for from the window's search is shown, whatever the field held.
        await pane.reveal(SettingsPage.applicationRowID("com.example.app-07"))
        #expect(list.searchField.stringValue.isEmpty && list.applications.count == 42 && !list.tableView.isHidden)

        // A switch that is turned keeps its row where it is.
        let row = try #require(list.row(withID: SettingsPage.applicationRowID("com.example.app-07")))
        let cell = try #require(list.tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? ExcludedApplicationCellView)
        cell.toggle.performClick(nil)
        #expect(services.preferences.excludedBundleIDs.contains("com.example.app-07"))
        #expect(list.row(withID: SettingsPage.applicationRowID("com.example.app-07")) == row)
    }

    @Test func aShortListOfAppsHasNoSearchField() async throws {
        let (pane, window) = settingsPane(.screen, services: try await makeServices())
        defer { window.close() }
        await pane.loaded()
        let list = try #require(pane.groupViews.compactMap(\.applications).first)
        #expect(list.searchField.isHiddenOrHasHiddenAncestor)
    }

    @Test func onlyTheRowsInSightAreMade() async throws {
        let services = try await makeServices(applications: (0..<600).map { .init(bundleID: "com.example.app\($0)", name: String(format: "App %03d", $0)) })
        let (pane, window) = settingsPane(.screen, services: services)
        defer { window.close() }
        await pane.loaded()
        pane.view.layoutSubtreeIfNeeded()
        let list = try #require(pane.groupViews.compactMap(\.applications).first)
        var made = 0
        list.tableView.enumerateAvailableRowViews { _, _ in made += 1 }
        #expect(list.tableView.numberOfRows == 600)
        #expect(made > 0 && made < 60)
        // The line under the toolbar is for rows scrolled under it: none at rest.
        #expect(!pane.isScrolledUnderToolbar)
        await pane.reveal(SettingsPage.applicationRowID("com.example.app400"))
        #expect(pane.isScrolledUnderToolbar)
    }
}
