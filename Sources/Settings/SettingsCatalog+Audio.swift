import Foundation

extension SettingsCatalog {
    var audio: SettingsPage {
        let preferences = services.preferences
        let monitor = services.permissions
        let s = strings, k = strings.words
        let recording = SettingsPage.Row(
            "audio.recording", s(.init("settings.audioRecording", defaultValue: "Audio Recording", comment: "In Settings, Audio: the switch that turns audio recording on and off: the recording of the sound the Mac plays and of what the microphone hears. The same setting as the Audio row of the app’s menu.")),
            keywords: k(.init("record audio, sound, microphone, on, off", comment: "Search words for the switch Audio Recording in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.audioRecording != .off }) { isOn, _ in preferences.audioRecording = isOn ? .on : .off }
        )
        let suggestion = SettingsPage.Row(
            "audio.suggestion", s(.init("Suggest recording audio when an app uses the microphone", comment: "In Settings, Audio: a switch. While it is on, the app offers to record audio when another app starts to use the microphone.")),
            searchTitle: s(.init("Audio Recording Suggestions", comment: "In Settings, Audio: the short name of the switch that offers to record audio when an app uses the microphone, shown as a search result.")),
            keywords: k(.init("microphone, call, meeting, offer, suggest, sound, record audio", comment: "Search words for the switch that offers to record audio in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.suggestsAudioRecording }) { isOn, _ in preferences.suggestsAudioRecording = isOn }
        )
        // The apps it leaves out are a page of their own, opened by a row that is dimmed with
        // the switch, as System Settings opens a list that belongs to a setting.
        var notSuggested = SettingsPage.Row(
            "audio.notSuggested", s(Self.notSuggestedTitle),
            keywords: k(.init("apps, exceptions, don’t suggest, list", comment: "Search words for the list of apps that the app does not suggest recording audio for, in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .subpage(.audioNotSuggested)
        )
        notSuggested.isEnabled = notSuggestedIsEnabled
        return SettingsPage(
            id: .audio, title: s(.init("settings.audio", defaultValue: "Audio", comment: "The name of the Audio pane of Settings, which holds the settings about recording audio, in its sidebar and its window’s title.")), symbolName: "waveform",
            section: .recording,
            keywords: k(.init("sound, microphone, recording, transcription, speech, privacy, local", comment: "Search words for the Audio pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("audio.about", examples.audio, s(.init("Audio recording records the sound your Mac plays and what the microphone hears while it is on. What is said is transcribed on this Mac for search.", comment: "In Settings, Audio: the line at the top of the pane that says what audio recording is."))),
                SettingsPage.Group(id: "audio.switch", content: .rows([recording])),
                SettingsPage.Group(
                    id: "audio.suggestion", title: s(.init("Recording Suggestions", comment: "In Settings, Audio: the title of the group with the switch that suggests recording audio when an app uses the microphone, and the list of apps it is not suggested for.")),
                    footer: s(.init("Follow the laws on recording other people where you and they are.", comment: "In Settings, Audio: a note under the switch that suggests recording audio.")),
                    preview: examples.notification, content: .rows(notificationRows(for: suggestion) + [notSuggested])
                ),
                permissionsGroup(on: .audio, [.microphone, .systemAudio]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    // MARK: - Don’t Suggest Recording For

    static let notSuggestedTitle = LocalizedStringResource("Don’t Suggest Recording For", comment: "In Settings, Audio: the row that opens the list of apps for which the app does not suggest recording audio, the title of that page, and the list’s name read by VoiceOver.")

    /// The list can be changed while suggestions are on and can be sent.
    private var notSuggestedIsEnabled: () -> Bool {
        { [preferences = services.preferences, notificationsAreUsable] in preferences.suggestsAudioRecording && notificationsAreUsable() }
    }

    /// The apps the user answered "Don’t Suggest" for, and those added here: a page of Audio.
    /// While the suggestion is off, or cannot be sent, the list cannot be changed and keeps its apps.
    var audioNotSuggested: SettingsPage {
        let preferences = services.preferences, monitor = services.permissions
        let s = strings
        var list = SettingsPage.AppList(
            rowPrefix: "audio.notSuggested.", chosen: { preferences.audioNotSuggestedBundleIDs },
            add: { preferences.audioNotSuggestedBundleIDs.formUnion($0) }, remove: { preferences.audioNotSuggestedBundleIDs.subtract($0) },
            isEnabled: notSuggestedIsEnabled, empty: s(Self.noApps),
            prompt: s(.init("Select apps to stop audio recording suggestions for.", comment: "In Settings, Audio: the sentence at the top of the sheet that adds apps to the list under Don’t Suggest Recording For.")),
            icons: apps, strings: strings,
            title: s(Self.notSuggestedTitle)
        )
        list.ask = services.settingsSystem.ask
        return SettingsPage(
            id: .audio, title: s(Self.notSuggestedTitle), symbolName: "waveform", section: .recording,
            groups: [
                SettingsPage.Group(
                    id: "audio.notSuggested.list",
                    description: s(.init(
                        "\(LocalizedText.appName) doesn’t suggest recording audio when these apps use the microphone.",
                        comment: "In Settings, Audio, Don’t Suggest Recording For: the description over the list of apps for which the app does not suggest recording audio. The placeholder is the app’s name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    content: .apps(list)
                ),
            ],
            refreshes: [(AppCatalog.didChangeNotification, apps), (.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }
}
