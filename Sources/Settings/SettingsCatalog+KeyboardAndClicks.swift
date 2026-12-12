import Foundation

extension SettingsCatalog {
    var keyboardAndClicks: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        return SettingsPage(
            id: .keyboardAndClicks, title: s(.init("Keyboard & Clicks", comment: "The name of the Keyboard & Clicks pane of Settings, which holds the settings of what the app records of typing and clicking, in its sidebar and its window’s title.")),
            symbolName: "cursorarrow.click.2", section: .recording,
            keywords: k(.init("typing, typed text, keys, clicks, mouse, trackpad, input", comment: "Search words for the Keyboard & Clicks pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("keyboardAndClicks.about", examples.keyboardAndClicks, s(.init("Records what you type and the buttons and links you click, and shows them in a moment’s info.", comment: "In Settings, Keyboard & Clicks: the line at the top of the pane that says what the source records. A moment’s info is the panel that tells what was done at a moment of the recording."))),
                SettingsPage.Group(id: "keyboardAndClicks.switch", content: .rows([
                    recordingSwitch(.typedText, id: "keyboardAndClicks.typedText", title: s(.init("Record Typed Text", comment: "In Settings, Keyboard & Clicks: a switch that turns the recording of what the user types on and off.")),
                                    keywords: k(.init("typing, keys, keyboard, text", comment: "Search words for the switch Record Typed Text in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                permissionsGroup(on: .keyboardAndClicks, [.accessibility]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }
}
