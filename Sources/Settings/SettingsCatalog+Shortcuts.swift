import Foundation

extension SettingsCatalog {
    var shortcuts: SettingsPage {
        let preferences = services.preferences
        let s = strings, k = strings.words
        return SettingsPage(id: .shortcuts, title: s(.init("Shortcuts", comment: "The name of the Shortcuts pane of Settings, which holds the keyboard shortcuts, in its sidebar and its window’s title.")), symbolName: "keyboard",
            keywords: k(.init("keyboard, hotkey, key", comment: "Search words for the Shortcuts pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")), groups: [
            SettingsPage.Group(id: "shortcuts.keys", content: .rows([
                SettingsPage.Row(
                    "shortcuts.search", s(.init("Search \(LocalizedText.appName)", comment: "In Settings, Shortcuts: the label of the keyboard shortcut that opens the app’s timeline and search. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")),
                    keywords: k(.init("hotkey, keyboard, open, timeline, overlay", comment: "Search words for the shortcut that opens the timeline in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .shortcut(GlobalShortcut.timeline.name, changed: preferences.shortcutsDidChange)
                ),
                SettingsPage.Row(
                    "shortcuts.marker", s(.init("Add Marker", comment: "A command that adds a marker at the moment shown, to find it again.")),
                    keywords: k(.init("hotkey, keyboard, bookmark, flag, mark", comment: "Search words for the shortcut Add Marker in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .shortcut(GlobalShortcut.marker.name, changed: preferences.shortcutsDidChange)
                ),
            ])),
            SettingsPage.Group(id: "shortcuts.scroll", content: .rows([
                SettingsPage.Row(
                    "shortcuts.scroll", s(.init("Use Control + Option + Scroll to open \(LocalizedText.appName)", comment: "In Settings, Shortcuts: a switch. While it is on, scrolling while holding the Control and Option keys opens the app’s timeline. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")),
                    searchTitle: s(.init("Open with Scroll", comment: "In Settings, Shortcuts: the short name of the switch that opens the app by scrolling while holding Control and Option, shown as a search result.")),
                    note: s(.init("Works over any app.", comment: "In Settings, Shortcuts: the note under the switch that opens the app by scrolling while holding Control and Option: the scroll may be over any app’s window.")),
                    keywords: k(.init("trackpad, mouse, gesture, wheel", comment: "Search words for the switch Open with Scroll in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.opensWithScrollGesture }) { isOn, _ in preferences.opensWithScrollGesture = isOn }
                ),
            ])),
        ])
    }
}
