import AppKit
import Testing
@testable import App

/// The Settings window: what it declares, what its search finds, the panes it makes, and
/// where Back and Forward lead.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SettingsWindowTests {
    private func makeServices() async throws -> AppServices {
        let folder = TemporaryFolder.current.appending(path: "Settings-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")))
        var system = SystemSources.test()
        system.settings.applications = {
            [.init(bundleID: "com.example.notes", name: "Notes"), .init(bundleID: "com.example.cafe", name: "Café")]
        }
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
        let index = SettingsSearchIndex(entries: entries)
        for entry in entries {
            #expect(index.results(for: entry.title, limit: .max).contains { $0.destination == entry.destination }, "\(entry.title)")
        }
        // Every row declared is an entry, and every group has its own identifier.
        for page in catalog.pages {
            #expect(Set(page.groups.map(\.id)).count == page.groups.count)
            for group in page.groups {
                guard case .rows(let rows) = group.content else { continue }
                for row in rows { #expect(destinations.contains(SettingsDestination(page.id, row: row.id))) }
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
        sidebar.searchField.stringValue = "retntion"
        sidebar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sidebar.searchField))
        #expect(sidebar.results?.map(\.title) == ["Retention Period"])
        let editor = NSTextView()
        #expect(sidebar.control(sidebar.searchField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(controller.destination == SettingsDestination(.storage, row: "storage.retention"))

        sidebar.searchField.stringValue = "zzz"
        sidebar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sidebar.searchField))
        #expect(sidebar.results?.isEmpty == true)
        sidebar.searchField.stringValue = ""
        sidebar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sidebar.searchField))
        #expect(sidebar.results == nil)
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
}
