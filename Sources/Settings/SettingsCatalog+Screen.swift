import Foundation

extension SettingsCatalog {
    var screen: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        return SettingsPage(
            id: .screen, title: s(.init("settings.screen", defaultValue: "Screen", comment: "The name of the Screen pane of Settings, which holds the settings of the pictures of the screen the app takes, in its sidebar and its window’s title.")),
            symbolName: "display", section: .recording,
            keywords: k(.init("pictures, screenshots, capture, display, monitor, apps, windows, titles, focus", comment: "Search words for the Screen pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("screen.about", examples.screen, s(.init("Takes pictures of the screen. You can scroll back through them or search for text and images.", comment: "In Settings, Screen: the line at the top of the pane that says what the source records."))),
                SettingsPage.Group(id: "screen.switch", content: .rows([
                    recordingSwitch(.screen, id: "screen.records", title: s(.init("Record Screen", comment: "In Settings, Screen: a switch that turns the pictures of the screen on and off. While it is off, the rest of the recording goes on.")),
                                    note: s(.init("The app and window in front are always recorded while recording is on.", comment: "Under Record Screen in Settings. The app and window in front are still recorded when the user turns off just the pictures.")),
                                    keywords: k(.init("pictures, screenshots, off, stop", comment: "Search words for the switch Record Screen in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                permissionsGroup(on: .screen, [.screenRecording]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }
}
