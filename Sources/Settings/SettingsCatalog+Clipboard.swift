import Foundation

extension SettingsCatalog {
    var clipboard: SettingsPage {
        let s = strings, k = strings.words
        return SettingsPage(
            id: .clipboard, title: s(.init("settings.clipboard", defaultValue: "Clipboard", comment: "The name of the Clipboard pane of Settings, which holds the settings of what the app records of what the user copies, in its sidebar and its window’s title.")),
            symbolName: "list.clipboard", section: .recording,
            keywords: k(.init("copy, paste, pasteboard", comment: "Search words for the Clipboard pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("clipboard.about", examples.clipboard, s(.init("Records the text you copy, and from which app.", comment: "In Settings, Clipboard: the line at the top of the pane that says what the source records."))),
                SettingsPage.Group(id: "clipboard.switch", content: .rows([
                    recordingSwitch(.clipboard, id: "clipboard.records", title: s(.init("Record Clipboard", comment: "In Settings, Clipboard: a switch that turns the recording of what the user copies on and off.")),
                                    keywords: k(.init("copied text, copied files, pasteboard history", comment: "Search words for the switch Record Clipboard in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
            ]
        )
    }
}
