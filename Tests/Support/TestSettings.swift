import AppKit
import Testing
@testable import App

/// A pane of Settings as the window shows it, in a window of its own that is never shown.
@MainActor func settingsPane(_ id: SettingsPage.ID, services: AppServices, apps: AppCatalog = .shared) -> (pane: SettingsPageViewController, window: NSWindow) {
    let pane = SettingsPageViewController(page: SettingsCatalog(services: services, apps: apps).page(id), preferences: services.preferences, motion: services.motion, clock: services.clock)
    let window = NSWindow(contentViewController: pane)
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: SettingsWindowController.detailWidth, height: 600))
    return (pane, window)
}

/// A page of Settings that a row opens, as the window shows it, in a window of its own that is never shown.
@MainActor func settingsSubpage(_ subpage: SettingsSubpage, services: AppServices, apps: AppCatalog = .shared) throws -> (pane: SettingsPageViewController, window: NSWindow) {
    let page = try #require(SettingsCatalog(services: services, apps: apps).page(subpage))
    let pane = SettingsPageViewController(page: page, preferences: services.preferences, motion: services.motion, clock: services.clock)
    let window = NSWindow(contentViewController: pane)
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: SettingsWindowController.detailWidth, height: 600))
    return (pane, window)
}

extension SettingsStrings {
    /// The app's words with every letter accented and every vowel doubled: what a language
    /// with longer words and other letters does to the panes and to search.
    static let accented = SettingsStrings(locale: Locale(identifier: "en"), system: { accent($0.text) }) { accent(String(localized: $0)) }

    private static func accent(_ text: String) -> String {
        let accents: [Character: String] = [
            "a": "áá", "e": "éé", "i": "íí", "o": "öö", "u": "üü", "c": "ç", "n": "ñ", "s": "š", "y": "ý", "z": "ž", "A": "Åå", "E": "Éé", "O": "Øø", "S": "Š",
        ]
        return String(text.flatMap { accents[$0] ?? String($0) })
    }

    /// The app's words with every Latin letter replaced by a Hebrew one: a language written
    /// from right to left.
    static let rightToLeft = SettingsStrings(locale: Locale(identifier: "he"), system: { hebrew($0.text) }) { hebrew(String(localized: $0)) }

    private static func hebrew(_ text: String) -> String {
        let letters = Array("אבגדהוזחטיכלמנסעפצקרשתךםןף")
        return String(text.map { character in
            guard character.isASCII, character.isLetter, let value = character.lowercased().first?.asciiValue else { return character }
            return letters[Int(value - 97)]
        })
    }
}
