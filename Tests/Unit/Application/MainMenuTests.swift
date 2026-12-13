import AppKit
import Testing
@testable import App

/// The app's menus in the menu bar: the system's standard ones for an app with no documents.
@MainActor @Suite(.temporaryFolder) struct MainMenuTests {
    @objc private final class Target: NSObject {
        @objc func about(_ sender: Any?) {}
        @objc func settings(_ sender: Any?) {}
    }

    private static func services() async throws -> AppServices {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "MainMenuTests-\(UUID().uuidString)")))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MainMenuTests-\(UUID().uuidString)")))
        return await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test())
    }

    /// Each item as its title and its key equivalent with modifiers, separators as "-".
    private static func items(of menu: NSMenu?) -> [String] {
        (menu?.items ?? []).map { item in
            guard !item.isSeparatorItem else { return "-" }
            guard !item.keyEquivalent.isEmpty else { return item.title }
            var keys = ""
            if item.keyEquivalentModifierMask.contains(.option) { keys += "⌥" }
            if item.keyEquivalentModifierMask.contains(.command) { keys += "⌘" }
            return "\(item.title) \(keys)\(item.keyEquivalent)"
        }
    }

    @Test func theMenusAreTheSystemsStandardOnes() async throws {
        let target = Target()
        let menu = MainMenu.make(target: target, aboutAction: #selector(Target.about(_:)), settingsAction: #selector(Target.settings(_:)))
        let name = LocalizedText.appName
        #expect(menu.items.map(\.title) == [name, "File", "Edit", "View", "Window", "Help"])
        let app = menu.items[0].submenu
        #expect(Self.items(of: app) == [
            "About \(name)", "-", "Settings… ⌘,", "-", "Services", "-",
            "Hide \(name) ⌘h", "Hide Others ⌥⌘h", "Show All", "-", "Quit \(name) ⌘q",
        ])
        #expect(app?.items[0].target === target && app?.items[2].target === target)
        #expect(Self.items(of: menu.items[1].submenu) == ["Close Window ⌘w"])
        #expect(Self.items(of: menu.items[2].submenu) == ["Undo ⌘z", "Redo ⌘Z", "-", "Cut ⌘x", "Copy ⌘c", "Paste ⌘v", "Delete", "Select All ⌘a"])
        #expect(Self.items(of: menu.items[3].submenu) == ["Back ⌘[", "Forward ⌘]", "-", "Search ⌘f"])
        // The system adds no items for tabs or a full screen, which no window of the app has.
        #expect(!NSWindow.allowsAutomaticWindowTabbing && !UserDefaults.standard.bool(forKey: "NSFullScreenMenuItemEverywhere"))
        let settings = SettingsWindowController(services: try await Self.services(), apps: AppCatalog())
        defer { settings.close() }
        let window = try #require(settings.window)
        #expect(window.tabbingMode == .disallowed && window.collectionBehavior.contains(.fullScreenNone))
        #expect(Self.items(of: menu.items[4].submenu) == ["Minimize ⌘m", "Zoom", "-", "Bring All to Front"])
        // The system fills these three.
        #expect(NSApp.servicesMenu === app?.items[4].submenu)
        #expect(NSApp.windowsMenu === menu.items[4].submenu)
        #expect(NSApp.helpMenu === menu.items[5].submenu)
    }
}
