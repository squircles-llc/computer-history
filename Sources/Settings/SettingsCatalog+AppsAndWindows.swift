import Foundation

extension SettingsCatalog {
    var appsAndWindows: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        var always = SettingsPage.Row("appsAndWindows.always", s(.init("The app and window in front are always recorded while recording is on.", comment: "In Settings, Apps & Windows: a line that says the app and window in front are recorded whatever the switches say, as long as recording is on.")))
        always.isSearchable = false
        return SettingsPage(
            id: .appsAndWindows, title: s(.init("Apps & Windows", comment: "The name of the Apps & Windows pane of Settings, which holds the settings of what the app records of apps and windows, in its sidebar and its window’s title.")),
            symbolName: "macwindow", section: .recording,
            keywords: k(.init("app, window, title, website, browser, address, text, focus", comment: "Search words for the Apps & Windows pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("appsAndWindows.about", examples.appsAndWindows, s(.init("Records the app and window in front, the titles of windows, the websites open in them and the text of windows.", comment: "In Settings, Apps & Windows: the line at the top of the pane that says what the source records."))),
                SettingsPage.Group(id: "appsAndWindows.switches", content: .rows([
                    always,
                    recordingSwitch(.windowText, id: "appsAndWindows.windowText", title: s(.init("Record Window Text", comment: "In Settings, Apps & Windows: a switch that turns the recording of the text of the window in front, and of what is selected in it, on and off.")),
                                    note: s(.init("The text of the window in front and what you select in it.", comment: "In Settings, Apps & Windows: the note under the switch Record Window Text.")),
                                    keywords: k(.init("text, selection, read, accessibility", comment: "Search words for the switch Record Window Text in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                permissionsGroup(on: .appsAndWindows, [.accessibility]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }
}
