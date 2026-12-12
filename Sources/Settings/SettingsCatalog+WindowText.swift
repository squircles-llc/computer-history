import Foundation

extension SettingsCatalog {
    var windowText: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        return SettingsPage(
            id: .windowText, title: s(.init("Window Text", comment: "A source of recording: the text of the window in front and what is selected in it. A row of the app's menu that turns it on and off, the name of its pane in Settings, and in a moment's info a source that was not recorded at a moment.")),
            symbolName: "text.alignleft", section: .recording,
            keywords: k(.init("website, browser, address, selection, accessibility", comment: "Search words for the Window Text pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("windowText.about", examples.windowText, s(.init("Records the text in the front window and what you select in it.", comment: "In Settings, Window Text: the line at the top of the pane that says what the source records."))),
                SettingsPage.Group(id: "windowText.switch", content: .rows([
                    recordingSwitch(.windowText, id: "windowText.records", title: s(.init("Record Window Text", comment: "In Settings, Window Text: a switch that turns the recording of the text of the window in front, and of what is selected in it, on and off.")),
                                    keywords: k(.init("text, selection, read, accessibility", comment: "Search words for the switch Record Window Text in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                permissionsGroup(on: .windowText, [.accessibility]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }
}
