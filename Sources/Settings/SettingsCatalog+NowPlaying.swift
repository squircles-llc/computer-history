import Foundation

extension SettingsCatalog {
    /// The name of the pane of what plays on the Mac, the name macOS gives it.
    private static let nowPlaying = LocalizedStringResource("Now Playing", comment: "The name of the Now Playing pane of Settings, which holds the switch of what plays on the Mac, by the name macOS gives it in Control Center, in its sidebar and its window’s title.")

    var nowPlaying: SettingsPage {
        let s = strings, k = strings.words
        let activity = services.activity
        var unreadable = SettingsPage.Row(
            "nowPlaying.unreadable", s(.init("Now Playing can’t be read on this version of macOS.", comment: "In Settings, Now Playing: a warning that the app can’t read what is playing on the Mac. Now Playing is the name macOS gives it in Control Center.")),
            keywords: k(.init("music, media", comment: "Search words for the warning that Now Playing can’t be read in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        )
        unreadable.image = .symbol("exclamationmark.triangle.fill")
        return SettingsPage(
            id: .nowPlaying, title: s(Self.nowPlaying), symbolName: "play.circle", section: .recording,
            keywords: k(.init("music, podcast, video, media, song, playing", comment: "Search words for the Now Playing pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("nowPlaying.about", examples.nowPlaying, s(.init("Records what plays on this Mac, as Now Playing in Control Center shows it: the title, the artist and the app.", comment: "In Settings, Now Playing: the line at the top of the pane that says what the source records. Now Playing is the name macOS gives it in Control Center."))),
                SettingsPage.Group(id: "nowPlaying.switch", content: .rows([
                    recordingSwitch(.nowPlaying, id: "nowPlaying.records", title: s(.init("Record Now Playing", comment: "In Settings, Now Playing: a switch that turns the recording of what plays on the Mac on and off. Now Playing is the name macOS gives it in Control Center.")),
                                    keywords: k(.init("music, media, off, stop", comment: "Search words for the switch Record Now Playing in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                // What the app cannot read on this Mac, whatever is allowed.
                SettingsPage.Group(id: "nowPlaying.unreadable", content: .loaded { _ in activity.canReadNowPlaying ? [] : [unreadable] }),
            ],
            refreshes: [(.activityLogDidChange, activity)]
        )
    }
}
