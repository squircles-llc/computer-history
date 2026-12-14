import Foundation

extension SettingsCatalog {
    var nowPlaying: SettingsPage {
        let s = strings, k = strings.words
        let activity = services.activity
        // The pane, its source and Control Center are named as Control Center names them.
        let nowPlaying = s(.nowPlaying), controlCenter = s(.controlCenter)
        var unreadable = SettingsPage.Row(
            "nowPlaying.unreadable", s(.init("\(nowPlaying) can’t be read on this version of macOS.", comment: "In Settings, Now Playing: a warning that the app can’t read what is playing on the Mac. The placeholder is the name of Now Playing in Control Center; where your language would change the name’s form in this sentence, word the sentence so that the name stands alone.")),
            keywords: k(.init("music, media", comment: "Search words for the warning that Now Playing can’t be read in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        )
        unreadable.image = .symbol("exclamationmark.triangle.fill")
        return SettingsPage(
            id: .nowPlaying, title: nowPlaying, symbolName: "play.circle", section: .recording,
            keywords: k(.init("music, podcast, video, media, song, playing", comment: "Search words for the Now Playing pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("nowPlaying.about", examples.nowPlaying, s(.init("Records what plays on this Mac, as \(nowPlaying) in \(controlCenter) shows it: the title, the artist and the app.", comment: "In Settings, Now Playing: the line at the top of the pane that says what the source records. The first placeholder is the name of Now Playing in Control Center, the second the name of Control Center; where your language would change a name’s form in this sentence, word the sentence so that each name stands alone, such as after a noun for what it is."))),
                SettingsPage.Group(id: "nowPlaying.switch", content: .rows([
                    recordingSwitch(.nowPlaying, id: "nowPlaying.records", title: s(.init("Record \(nowPlaying)", comment: "In Settings, Now Playing: a switch that turns the recording of what plays on the Mac on and off. The placeholder is the name of Now Playing in Control Center; where your language would change the name’s form in this sentence, word the sentence so that the name stands alone.")),
                                    keywords: k(.init("music, media, off, stop", comment: "Search words for the switch Record Now Playing in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                // What the app cannot read on this Mac, whatever is allowed.
                SettingsPage.Group(id: "nowPlaying.unreadable", content: .loaded { _ in activity.canReadNowPlaying ? [] : [unreadable] }),
            ],
            refreshes: [(.activityLogDidChange, activity)]
        )
    }
}
