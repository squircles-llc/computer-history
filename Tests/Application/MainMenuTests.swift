import AppKit
import Testing
@testable import App

/// The app's menus in the menu bar: the system's standard ones for an app with no documents.
@MainActor @Suite struct MainMenuTests {
    @objc private final class Target: NSObject {
        @objc func about(_ sender: Any?) {}
        @objc func settings(_ sender: Any?) {}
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

    @Test func theMenusAreTheSystemsStandardOnes() throws {
        let target = Target()
        let menu = MainMenu.make(target: target, aboutAction: #selector(Target.about(_:)), settingsAction: #selector(Target.settings(_:)))
        #expect(menu.items.map(\.title) == ["Computer History", "File", "Edit", "View", "Window", "Help"])
        let app = menu.items[0].submenu
        #expect(Self.items(of: app) == [
            "About Computer History", "-", "Settings… ⌘,", "-", "Services", "-",
            "Hide Computer History ⌘h", "Hide Others ⌥⌘h", "Show All", "-", "Quit Computer History ⌘q",
        ])
        #expect(app?.items[0].target === target && app?.items[2].target === target)
        #expect(Self.items(of: menu.items[1].submenu) == ["Close Window ⌘w"])
        #expect(Self.items(of: menu.items[2].submenu) == ["Undo ⌘z", "Redo ⌘Z", "-", "Cut ⌘x", "Copy ⌘c", "Paste ⌘v", "Delete", "Select All ⌘a"])
        #expect(Self.items(of: menu.items[3].submenu) == ["Back ⌘[", "Forward ⌘]", "-", "Search ⌘f"])
        #expect(Self.items(of: menu.items[4].submenu) == ["Minimize ⌘m", "Zoom", "-", "Bring All to Front"])
        // The system fills these three.
        #expect(NSApp.servicesMenu === app?.items[4].submenu)
        #expect(NSApp.windowsMenu === menu.items[4].submenu)
        #expect(NSApp.helpMenu === menu.items[5].submenu)
    }
}
