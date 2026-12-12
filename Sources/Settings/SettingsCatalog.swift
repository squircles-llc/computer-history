import AppKit

/// What Settings holds: the seven panes, each as groups of rows, declared once. The window
/// shows them, search finds them, and a link from elsewhere in the app names a row by its
/// identifier here.
final class SettingsCatalog {
    /// The width of a pane's rows inside their group, for a view of the app's own in a row.
    static let rowContentWidth = SettingsWindowController.detailWidth - 2 * SettingsPageViewController.margin - 2 * SettingsRowView.inset

    private let services: AppServices
    /// The words of the panes, and the language they are searched in.
    let strings: SettingsStrings
    private(set) var pages: [SettingsPage] = []
    /// Where the panes take the names and icons of apps from.
    private let apps: AppCatalog

    init(services: AppServices, strings: SettingsStrings = .app, apps: AppCatalog = .shared) {
        self.services = services
        self.strings = strings
        self.apps = apps
        pages = [general, screen, audio, storage, search, devices, permissions, shortcuts]
    }

    func page(_ id: SettingsPage.ID) -> SettingsPage {
        pages.first { $0.id == id }!
    }

    // MARK: - Search

    /// The panes and the rows declared in them, as entries of the search index.
    var entries: [SettingsSearchIndex.Entry] {
        pages.flatMap { page in
            [SettingsSearchIndex.Entry(destination: SettingsDestination(page.id), title: page.title, keywords: page.keywords, page: page.title)]
                + page.groups.flatMap { group -> [SettingsSearchIndex.Entry] in
                    guard case .rows(let rows) = group.content else { return [] }
                    return rows.compactMap { entry(for: $0, in: group, of: page) }
                }
        }
    }

    /// The rows that come from data, read now: the apps, the devices.
    func loadedEntries() async -> [SettingsSearchIndex.Entry] {
        var entries: [SettingsSearchIndex.Entry] = []
        for page in pages {
            for group in page.groups {
                switch group.content {
                case .rows:
                    break
                case .loaded(let read, _):
                    entries += await read().compactMap { entry(for: $0, in: group, of: page) }
                case .apps(let list):
                    let chosen = list.chosen()
                    entries += chosen.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: list.rowPrefix + $0), title: list.icons.name(for: $0), keywords: [$0],
                            group: group.title, page: page.title
                        )
                    }
                    // An app that is not on the list is found too, and leads to the list, where it is added.
                    guard list.findsOtherApps else { break }
                    let known = Set(chosen.map { $0.lowercased() } + [Bundle.main.bundleIdentifier?.lowercased()].compactMap { $0 })
                    entries += await list.icons.applications().filter { !known.contains($0.bundleID.lowercased()) }.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: group.id), title: $0.name, keywords: [$0.bundleID], group: group.title, page: page.title
                        )
                    }
                }
            }
        }
        return entries
    }

    /// A row as search finds it: by its search title when it has one, its label then among
    /// what else is said of it. `nil` for a row that only informs.
    private func entry(for row: SettingsPage.Row, in group: SettingsPage.Group, of page: SettingsPage) -> SettingsSearchIndex.Entry? {
        guard row.isSearchable else { return nil }
        return SettingsSearchIndex.Entry(
            destination: SettingsDestination(page.id, row: row.id), title: row.searchTitle ?? row.title, keywords: row.keywords, group: group.title,
            page: page.title,
            note: [row.searchTitle == nil || row.isCode ? nil : row.title, row.note(), group.description, group.footer].compactMap { $0 }.joined(separator: "\n")
        )
    }

    // MARK: - General

    private var general: SettingsPage {
        let preferences = services.preferences
        let system = services.settingsSystem
        let s = strings, k = strings.words
        let monitor = services.permissions
        // The reminder is a notification. While notifications are turned off its switch is
        // dimmed and keeps its value, and a note under it says why, with a button to where
        // they are turned on. While the user has not decided, the switch can be used: the
        // system's request comes at the first pause.
        var reminder = SettingsPage.Row(
            "general.reminder", s(.init("Remind me after recording has been paused for an hour", comment: "In Settings, General: a switch that sends a notification once recording has been paused for an hour.")), searchTitle: s(.init("Pause Reminder", comment: "In Settings, General: the short name of the switch that reminds the user after recording has been paused for an hour, shown as a search result.")),
            note: Self.reminderAdvice(in: monitor.state(of: .notifications), strings: s),
            keywords: k(.init("notification, pause, resume, alert, reminder", comment: "Search words for the pause reminder in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.remindsWhenPaused }) { isOn, _ in preferences.remindsWhenPaused = isOn }
        )
        reminder.noteVaries = true
        reminder.noteButton = ({ Self.reminderButtonTitle(strings: s) }, { monitor.allow(.notifications) })
        reminder.isEnabled = { monitor.state(of: .notifications) != .refused }
        var command = SettingsPage.Row(
            "general.agentCommand", AgentServer.command(), searchTitle: s(.init("MCP Server Command", comment: "In Settings, General: the short name of the row that shows the command an AI agent runs to read the recordings, shown as a search result. MCP is the Model Context Protocol.")),
            note: s(.init("To connect an agent, add this command to it as an MCP server.", comment: "In Settings, General: the note under the command an AI agent runs to read the recordings. MCP is the Model Context Protocol.")),
            keywords: k(.init("MCP, Model Context Protocol, server, connect, copy, command", comment: "Search words for the command that connects an AI agent in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .button(title: s(.copy), isDestructive: false) { _ in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(AgentServer.command(), forType: .string)
            }
        )
        command.isCode = true
        return SettingsPage(id: .general, title: s(.init("General", comment: "The name of the General pane of Settings, in its sidebar and its window’s title.")), symbolName: "gearshape", groups: [
            SettingsPage.Group(id: "general.application", content: .rows([
                SettingsPage.Row(
                    "general.login", s(.init("Open at Login", comment: "In Settings, General: a switch that opens the app when the user logs in.")), keywords: k(.init("startup, start, launch, boot, login items, autostart", comment: "Search words for the switch Open at Login in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: system.opensAtLogin) { isOn, view in
                        do { try system.setOpensAtLogin(isOn) } catch { view.presentError(error) }
                    }
                ),
                SettingsPage.Row(
                    "general.dock", s(.init("Show in Dock", comment: "In Settings, General: a switch that shows the app’s icon in the Dock.")), keywords: k(.init("icon, app switcher, menu bar", comment: "Search words for the switch Show in Dock in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.showsInDock }) { isOn, _ in preferences.showsInDock = isOn }
                ),
            ])),
            SettingsPage.Group(id: "general.reminder", content: .rows([reminder])),
            SettingsPage.Group(id: "general.agents", title: s(.init("Agents", comment: "In Settings, General: the title of the group of settings about AI agents that read the recordings.")), content: .rows([
                SettingsPage.Row(
                    "general.agents", AgentServer.allowTitle, searchTitle: s(.init("External Agents", comment: "In Settings, General: the short name of the switch that lets AI agents on this Mac read the recordings, shown as a search result.")),
                    note: s(.init(
                        "Agents on this Mac can search and read what \(LocalizedText.appName) recorded, except apps you excluded. They can’t change anything.",
                        comment: "In Settings, General: the note under the switch that lets AI agents on this Mac read the recordings. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    keywords: k(.init("MCP, Model Context Protocol, AI, assistant, server, tools", comment: "Search words for the switch that lets AI agents read the recordings in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.allowsAgents }) { isOn, _ in preferences.allowsAgents = isOn }
                ),
                command,
            ])),
        ], refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() })
    }

    /// What the note under the reminder says in a state of the Notifications permission;
    /// `nil` where it says nothing.
    static func reminderAdvice(in state: PermissionState, strings s: SettingsStrings = .app) -> String? {
        switch state {
        case .refused: s(.init("Notifications are turned off for \(LocalizedText.appName).", comment: "In Settings, General: the note under the pause reminder while the app’s notifications are turned off in System Settings. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."))
        case .limited: Permission.notifications.advice(in: .limited)
        case .allowed, .notDecided: nil
        }
    }

    /// The row that deletes every recording, and its alert's button that does.
    /// What a list of apps says while it is empty.
    private static let noApps = LocalizedStringResource("No Apps", comment: "In Settings, what a list of apps the user chose shows when it is empty.")

    private static let deleteAllDataTitle = LocalizedStringResource("Delete All Data", comment: "In Settings, Storage: the row that deletes all recordings, and the button of its alert that deletes them.")

    /// What plays on the Mac, by the name macOS gives it.
    private static let nowPlaying = LocalizedStringResource("Now Playing", comment: "What was playing on the Mac, by the name macOS gives it in Control Center: a kind of activity that could not be recorded or read for a stretch, or a warning in Settings that it can’t be read.")

    /// The button that opens the app's page in Notifications.
    static func reminderButtonTitle(strings s: SettingsStrings = .app) -> String {
        let place = Permission.notifications.settingsPlace
        return place == SystemSettingsNames.systemSettings
            ? s(.init("Open \(place)…", comment: "A command that opens where a permission is given: an item of the app’s menu, or a button in Settings. The placeholder is the name of that place in System Settings."))
            : s(.init("Open \(place) Settings…", comment: "In Settings, General: a button under the pause reminder that opens the app’s page in the Notifications settings. The placeholder is the name of that pane of System Settings, such as Notifications."))
    }


    // MARK: - Screen

    private var screen: SettingsPage {
        let preferences = services.preferences
        let s = strings, k = strings.words
        let list = SettingsPage.AppList(
            rowPrefix: "screen.exclude.", chosen: { preferences.excludedBundleIDs },
            add: { preferences.excludedBundleIDs.formUnion($0) }, remove: { preferences.excludedBundleIDs.subtract($0) }, isEnabled: { true },
            empty: s(Self.noApps), prompt: s(.init("Select apps to exclude from recordings.", comment: "In Settings, Screen: the sentence at the top of the sheet that adds apps to the list of apps to exclude.")),
            findsOtherApps: true, icons: apps, strings: strings
        )
        var local = SettingsPage.Row("screen.local", s(.init("Screen recordings are stored locally and never leave this Mac.", comment: "In Settings, Screen: a note at the top of the pane.")))
        // It says something and sets nothing: the pane is found by its words.
        local.isSearchable = false
        return SettingsPage(
            id: .screen, title: s(.init("settings.screen", defaultValue: "Screen", comment: "The name of the Screen pane of Settings, which holds the settings about recording the screen, in its sidebar and its window’s title.")), symbolName: "display",
            keywords: k(.init("display, recording, capture, privacy, local, cloud, upload", comment: "Search words for the Screen pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(id: "screen.local", content: .rows([local])),
                SettingsPage.Group(
                    id: "screen.exclude", title: s(.init("Exclude Apps", comment: "In Settings, Screen: the title of the list of the apps whose windows are left out of the recording.")),
                    description: s(.init("The windows of these apps are left out of every frame.", comment: "In Settings, Screen: the description of the list of apps to exclude from the recording, between the list’s title and the list.")), content: .apps(list)
                ),
            ]
        )
    }

    // MARK: - Audio

    private var audio: SettingsPage {
        let preferences = services.preferences
        let monitor = services.permissions
        let s = strings, k = strings.words
        var local = SettingsPage.Row("audio.local", s(.init("Audio recordings are stored locally and never leave this Mac.", comment: "In Settings, Audio: a note at the top of the pane.")))
        // It says something and sets nothing: the pane is found by its words.
        local.isSearchable = false
        // The menu's Audio switch. While recording is paused it is dimmed and keeps its state.
        var record = SettingsPage.Row(
            "audio.record", s(.init("Record Audio", comment: "In Settings, Audio: a switch. While it is on, the app records the sound the Mac plays and what the microphone hears.")),
            note: preferences.audioRecording == .thisTimeOnly
                ? s(.init("The sound your Mac plays and what the microphone hears. What is said is transcribed on this Mac and found by search. Recording stops when the microphone is no longer in use.", comment: "In Settings, Audio: the note under the switch Record Audio while audio is recorded only for as long as an app uses the microphone."))
                : s(.init("The sound your Mac plays and what the microphone hears. What is said is transcribed on this Mac and found by search.", comment: "In Settings, Audio: the note under the switch Record Audio, which says what is recorded and what is done with it.")),
            keywords: k(.init("sound, microphone, mic, speaker, voice, call, meeting, transcribe, transcript", comment: "Search words for the switch Record Audio in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.audioRecording.isOn }) { isOn, _ in preferences.audioRecording = isOn ? .on : .off }
        )
        record.noteVaries = true
        record.isEnabled = { preferences.isRecordingEnabled }
        let apps = apps
        let suggestion = SettingsPage.Row(
            "audio.suggestion", s(.init("Suggest recording audio when an app uses the microphone", comment: "In Settings, Audio: a switch. While it is on, the app offers to record audio when another app starts to use the microphone.")),
            searchTitle: s(.init("Audio Recording Suggestions", comment: "In Settings, Audio: the short name of the switch that offers to record audio when an app uses the microphone, shown as a search result.")),
            keywords: k(.init("microphone, call, meeting, offer, suggest, sound, record audio", comment: "Search words for the switch that offers to record audio in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.suggestsAudioRecording }) { isOn, _ in preferences.suggestsAudioRecording = isOn }
        )
        // The apps the user answered "Don’t Suggest" for, and those added here. While the
        // suggestion is off the list cannot be changed and keeps its apps.
        let notSuggested = SettingsPage.AppList(
            rowPrefix: "audio.notSuggested.", chosen: { preferences.audioNotSuggestedBundleIDs },
            add: { preferences.audioNotSuggestedBundleIDs.formUnion($0) }, remove: { preferences.audioNotSuggestedBundleIDs.subtract($0) },
            isEnabled: { preferences.suggestsAudioRecording }, empty: s(Self.noApps),
            prompt: s(.init("Select apps to stop audio recording suggestions for.", comment: "In Settings, Audio: the sentence at the top of the sheet that adds apps to the list under Don’t Suggest Recording For.")),
            icons: apps, strings: strings
        )
        let permissions = [Permission.microphone, .systemAudio].map { permission in
            var row = permissionRow(permission, id: "audio.\(permission.rawValue)", keywords: [])
            // Search finds the permission in the Permissions pane.
            row.isSearchable = false
            return row
        }
        return SettingsPage(
            id: .audio, title: s(.init("settings.audio", defaultValue: "Audio", comment: "The name of the Audio pane of Settings, which holds the settings about recording audio, in its sidebar and its window’s title.")), symbolName: "waveform",
            keywords: k(.init("sound, microphone, recording, transcription, speech, privacy, local", comment: "Search words for the Audio pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(id: "audio.local", content: .rows([local])),
                SettingsPage.Group(
                    id: "audio.recording",
                    footer: s(.init("Apps you exclude in Screen settings are left out of the sound your Mac plays. While one of them uses the microphone, the microphone isn’t recorded.", comment: "In Settings, Audio: the note under the switch Record Audio. Screen is the name of another pane of Settings, where apps are excluded from the recording.")),
                    content: .rows([record])
                ),
                SettingsPage.Group(
                    id: "audio.suggestion",
                    footer: s(.init("Follow the laws on recording other people where you and they are.", comment: "In Settings, Audio: a note under the switch that suggests recording audio.")), content: .rows([suggestion])
                ),
                SettingsPage.Group(
                    id: "audio.notSuggested", title: s(.init("Don’t Suggest Recording For", comment: "In Settings, Audio: the title of the list of apps for which the app no longer suggests recording audio.")),
                    description: s(.init("\(LocalizedText.appName) doesn’t suggest recording audio when these apps use the microphone.", comment: "In Settings, Audio: the description of the list of apps under Don’t Suggest Recording For, between the list’s title and the list. The placeholder is the app’s name as translated for the Finder.")),
                    content: .apps(notSuggested)
                ),
                SettingsPage.Group(
                    id: "audio.permissions", title: s(.init("Permissions", comment: "The name of the Permissions pane of Settings, in its sidebar and its window’s title.")),
                    content: .rows(permissions)
                ),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    /// A permission's row: its name in System Settings, whether it is allowed, what it is
    /// for, and the button that asks for it or opens where it is given.
    private func permissionRow(_ permission: Permission, id: String, keywords: [String]) -> SettingsPage.Row {
        let monitor = services.permissions
        let s = strings
        return SettingsPage.Row(
                id, permission.settingsPlace,
                note: LocalizedText.sentences([permission.purpose, permission.advice(in: monitor.state(of: permission))].compactMap { $0 }),
                keywords: keywords,
                control: .status({
                    let isGranted = !monitor.missing.contains(permission)
                    // Allowing shows the system's request where it still shows one, else the
                    // list in System Settings; what is allowed is taken away there.
                    return SettingsPage.Status(
                        isGood: isGranted,
                        text: isGranted
                            ? s(.init("Allowed", comment: "In Settings, Permissions: beside a permission’s name, when the user has given it."))
                            : s(.init("Not Allowed", comment: "In Settings, Permissions: beside a permission’s name, when the user has not given it.")),
                        buttonTitle: isGranted
                            ? s(.init("Open \(SystemSettingsNames.systemSettings)", comment: "In Settings, Permissions: a button beside a permission that is given, which opens where it can be taken away. The placeholder is the name of System Settings."))
                            : s(.init("Allow…", comment: "In Settings, Permissions: a button beside a permission that is not given, which asks for it or opens where it is given."))
                    )
                }, action: { monitor.allow(permission) })
            )
    }

    // MARK: - Storage

    private var storage: SettingsPage {
        let services = services
        let preferences = services.preferences
        let periods = RetentionPeriod.allCases
        let s = strings, k = strings.words
        return SettingsPage(
            id: .storage, title: s(.init("Storage", comment: "The name of the Storage pane of Settings, in its sidebar and its window’s title.")), symbolName: "externaldrive",
            keywords: k(.init("disk, space, library, data", comment: "Search words for the Storage pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(id: "storage.space", content: .rows([
                    SettingsPage.Row(
                        "storage.used", s(.init("Disk Space Used", comment: "In Settings, Storage: the label of the row that shows how much disk space the recordings use.")),
                        keywords: k(.init("storage, size, usage, library, GB", comment: "Search words for the row Disk Space Used in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .value {
                            guard let statistics = try? await services.library.statistics() else { return "" }
                            let size = statistics.byteCount.formatted(.byteCount(style: .file))
                            return statistics.earliestDate.map {
                                s(.init(
                                    "\(size) (since \($0.formatted(date: .abbreviated, time: .omitted)))",
                                    comment: "In Settings, Storage: how much disk space the recordings use, and since when. The first placeholder is the size, such as 12.4 GB; the second is the date of the earliest recording."
                                ))
                            } ?? size
                        }
                    ),
                    SettingsPage.Row(
                        "storage.retention", s(.init("Retention Period", comment: "In Settings, Storage: the label of a pop-up menu that chooses how long recordings are kept before they are deleted.")),
                        note: s(.init(
                            "If you reduce the retention period, you will save more space. This will also limit how far back you can search.",
                            comment: "In Settings, Storage: the note under the retention period."
                        )),
                        keywords: k(.init("keep, delete old, history, duration, how long, age, expire", comment: "Search words for the retention period in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .popUp(options: periods.map(\.title), selection: { periods.firstIndex(of: preferences.retentionPeriod) ?? 0 }) { index, view, revert in
                            Self.setRetention(periods[index], preferences: preferences, strings: s, from: view, revert: revert)
                        }
                    ),
                ])),
                SettingsPage.Group(id: "storage.delete", content: .rows([
                    SettingsPage.Row(
                        "storage.deleteAll", s(Self.deleteAllDataTitle),
                        keywords: k(.init("erase, reset, remove, clear, wipe, trash, recordings", comment: "Search words for the row Delete All Data in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .button(title: s(.init("Delete…", comment: "In Settings, Storage: a button that asks whether to delete all recordings, then deletes them.")), isDestructive: true) { view in Self.deleteAllData(services: services, strings: s, from: view) }
                    ),
                ])),
            ],
            // Old recordings are deleted a moment after the retention period changes; all, when the user asks.
            refreshes: [(.libraryDidDeleteRecordings, nil)]
        )
    }

    private static func setRetention(_ period: RetentionPeriod, preferences: Preferences, strings s: SettingsStrings, from view: NSView, revert: @escaping () -> Void) {
        guard period != preferences.retentionPeriod else { return }
        guard period.cutoff() != nil, let window = view.window else {
            preferences.retentionPeriod = period
            return
        }
        let alert = NSAlert()
        alert.messageText = s(.init(
            "This will delete all data older than \(period.title). Are you sure you want to proceed?",
            comment: "In Settings, Storage: an alert shown when a shorter retention period is chosen. The placeholder is the retention period, such as 3 months."
        ))
        alert.addButton(withTitle: s(.delete))
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { preferences.retentionPeriod = period } else { revert() }
        }
    }

    private static func deleteAllData(services: AppServices, strings s: SettingsStrings, from view: NSView) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = s(.init(
            "Are you sure you want to permanently delete all \(LocalizedText.appName) recordings?",
            comment: "In Settings, Storage: an alert shown before all recordings are deleted. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
        ))
        alert.informativeText = s(.init("This cannot be undone.", comment: "In Settings, Storage: the text of the alert shown before all recordings are deleted."))
        alert.addButton(withTitle: s(Self.deleteAllDataTitle))
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task {
                // Capture restarts on its own afterwards if it was enabled.
                await services.capture.shutDown()
                await services.audio.stop()
                await services.activity.shutDown()
                try? await services.library.deleteAll()
                await services.semanticIndex.reset()
                services.activity.start()
                services.capture.restart(after: .zero)
                services.audio.synchronize()
                NotificationCenter.default.post(name: .libraryDidDeleteRecordings, object: nil)
            }
        }
    }

    // MARK: - Search

    private var search: SettingsPage {
        let services = services
        let s = strings, k = strings.words
        func model(_ id: String, _ title: String, _ store: ModelStore, _ wording: ModelStatusView.Wording, keywords: [String]) -> SettingsPage.Row {
            SettingsPage.Row(id, title, keywords: keywords, control: .view {
                ModelStatusView(store: store, wording: wording, width: Self.rowContentWidth, offersDeletion: true)
            })
        }
        return SettingsPage(id: .search, title: s(.init("settings.search", defaultValue: "Search", comment: "The name of the Search pane of Settings, which holds the models search uses and how far the recordings are prepared, in its sidebar and its window’s title.")),
            symbolName: "magnifyingglass", keywords: k(.init("models, indexing, find", comment: "Search words for the Search pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")), groups: [
            SettingsPage.Group(id: "search.models", content: .rows([
                model(
                    "search.searchModel", s(.init("Search Model", comment: "The name of the search model, which finds text by meaning: a button of the search panel that offers it, and its row in Settings.")), services.searchModel, .search,
                    keywords: k(.init("model, download, meaning, semantic, similar, AI", comment: "Search words for the search model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
                model(
                    "search.pictureModel", s(.init("Picture Model", comment: "In Settings, Search: the name of the model that finds pictures by what they show.")), services.pictureModel, .pictures,
                    keywords: k(.init("model, download, image, photo, visual, AI", comment: "Search words for the picture model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
                model(
                    "search.rankingModel", s(.init("Ranking Model", comment: "In Settings, Search: the name of the model that puts the best results first.")), services.rerankerModel, .ranking,
                    keywords: k(.init("model, download, order, relevance, best, AI", comment: "Search words for the ranking model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
                model(
                    "search.transcriptionModel", s(.init("Transcription Model", comment: "In Settings, Search: the name of the model that writes down what was said in recorded audio.")), services.transcriptionModel,
                    .transcription, keywords: k(.init("model, download, speech, audio, voice, transcript, said, AI", comment: "Search words for the transcription model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
            ])),
            SettingsPage.Group(id: "search.status", content: .rows([
                SettingsPage.Row(
                    "search.status", s(.init("Status", comment: "In Settings, Search: the label of the row that shows how far the recordings are prepared for search.")),
                    keywords: k(.init("indexing, progress, preparing, ready", comment: "Search words for the search status in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")), control: .view {
                    let readiness = SearchReadinessView(width: Self.rowContentWidth)
                    readiness.read = { try? await services.indexingProgress() }
                    return readiness
                }),
            ])),
        ])
    }

    // MARK: - Devices

    private var devices: SettingsPage {
        let library = services.library, apps = apps
        let s = strings, k = strings.words
        return SettingsPage(
            id: .devices, title: s(.init("Devices", comment: "The name of the Devices pane of Settings, which lists the user’s other devices, in its sidebar and its window’s title.")),
            symbolName: "laptopcomputer.and.iphone", keywords: k(.init("iPhone, iPad, Mac, Apple Watch, name, rename", comment: "Search words for the Devices pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(
                    id: "devices.list",
                    description: s(.init(
                        "macOS reports the activity of the devices signed in to your Apple Account, but not their names. Give each a name to tell them apart in a moment’s info.",
                        comment: "In Settings, Devices: the description over the list of the user’s other devices, each with a field for its name. A moment’s info is the panel that tells what was done at a moment of the recording."
                    )),
                    content: .loaded({
                        let reported = (try? await library.reportedDevices()) ?? []
                        // This Mac is the one with a hardware identifier; it is named by the system.
                        return reported.filter { $0.device.identifier == nil }.sorted { $0.interval.end > $1.interval.end }.map { Self.row(for: $0, library: library, strings: s, apps: apps) }
                    }, empty: s(.init(
                        "No other device’s activity has been reported. It is read with \(Permission.fullDiskAccess.settingsPlace) once you allow it.",
                        comment: "In Settings, Devices: what the list of devices shows when it is empty. The placeholder is the name of the Full Disk Access permission in System Settings."
                    )))
                ),
            ],
            // A device's most used apps are named once their names are known.
            refreshes: [(AppCatalog.didChangeNotification, apps)]
        )
    }

    /// A device's row: what macOS says it is, its system's build, the days and number of
    /// records reported and the apps most used on it, with a field for the name the user gives it.
    private static func row(for reported: ReportedDevice, library: Library, strings s: SettingsStrings, apps: AppCatalog) -> SettingsPage.Row {
        let device = reported.device
        let kind = MomentDescription.platformName(device.platform)
        let interval = reported.interval
        let days = Calendar.current.isDate(interval.start, inSameDayAs: interval.end)
            ? interval.start.formatted(.dateTime.month(.abbreviated).day())
            : (interval.start..<interval.end).formatted(.interval.month(.abbreviated).day())
        let records = s(.init("\(reported.recordCount) records", comment: "In Settings, Devices: how many records of a device’s activity macOS reported."))
        let build = device.systemBuild.map { s(.init("Build \($0)", comment: "In Settings, Devices: the build of the system a device runs. The placeholder is the build’s identifier, such as 24C65.")) }
        let facts = LocalizedText.facts([build, days, records].compactMap { $0 })
        let applications = reported.applications.prefix(2).map(apps.name(for:))
        let used = applications.isEmpty
            ? s(.init("Most used: none reported", comment: "In Settings, Devices: under a device, when macOS reported no app used on it."))
            : s(.init("Most used: \(applications.formatted(.list(type: .and, width: .narrow)))", comment: "In Settings, Devices: the apps used most on a device. The placeholder is a list of app names."))
        var row = SettingsPage.Row(
            "devices.\(device.id)", kind, note: facts + "\n" + used, keywords: [device.label ?? ""] + applications,
            control: .textField(value: device.label ?? "", placeholder: kind) { try? await library.setLabel($0, forDevice: device.id) }
        )
        // The identifier that the system's sync gives the device, for whoever needs to tell
        // two devices of one kind apart by it.
        row.toolTip = device.syncIdentifier
        return row
    }

    // MARK: - Permissions

    private var permissions: SettingsPage {
        let monitor = services.permissions
        let activity = services.activity
        let s = strings, k = strings.words
        let keywords: [Permission: [String]] = [
            .screenRecording: k(.init("privacy, security, access, allow, permission, capture, screenshot, screen", comment: "Search words for the Screen Recording permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            .accessibility: k(.init("privacy, security, access, allow, permission, keyboard, typing, clicks, accessibility", comment: "Search words for the Accessibility permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            .microphone: k(.init("privacy, security, access, allow, permission, mic, audio, sound, voice", comment: "Search words for the Microphone permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            .systemAudio: k(.init("privacy, security, access, allow, permission, sound, audio, speaker", comment: "Search words for the System Audio Recording permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            .fullDiskAccess: k(.init("privacy, security, access, allow, permission, files, folders, devices", comment: "Search words for the Full Disk Access permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            .contacts: k(.init("privacy, security, access, allow, permission, people, names, address book", comment: "Search words for the Contacts permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            .notifications: k(.init("privacy, security, access, allow, permission, alerts, banner, reminder", comment: "Search words for the Notifications permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
        ]
        let rows = Permission.allCases.map { permissionRow($0, id: "permissions.\($0.rawValue)", keywords: keywords[$0] ?? []) }
        var unreadable = SettingsPage.Row(
            "permissions.nowPlaying", s(.init("Now Playing can’t be read on this version of macOS.", comment: "In Settings, Permissions: a warning that the app can’t read what is playing on the Mac. Now Playing is the name macOS gives it in Control Center.")),
            searchTitle: s(Self.nowPlaying), keywords: k(.init("music, media", comment: "Search words for the warning that Now Playing can’t be read in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        )
        unreadable.symbol = ("exclamationmark.triangle.fill", nil)
        return SettingsPage(
            id: .permissions, title: s(.init("Permissions", comment: "The name of the Permissions pane of Settings, in its sidebar and its window’s title.")), symbolName: "hand.raised",
            keywords: k(.init("privacy, security, access, allow", comment: "Search words for the Permissions pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(
                    id: "permissions.list",
                    description: s(.init(
                        "\(LocalizedText.appName) keeps working without a permission and records what it can. Each permission is given in \(SystemSettingsNames.systemSettings).",
                        comment: "In Settings, Permissions: the description over the list of permissions. The second placeholder is the name of System Settings. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    content: .rows(rows)
                ),
                // What the app cannot read on this Mac, whatever is allowed.
                SettingsPage.Group(id: "permissions.unreadable", content: .loaded({ activity.canReadNowPlaying ? [] : [unreadable] }, empty: nil)),
            ],
            refreshes: [(.permissionsDidChange, monitor)],
            willAppear: { monitor.check() }
        )
    }

    // MARK: - Shortcuts

    private var shortcuts: SettingsPage {
        let preferences = services.preferences
        let s = strings, k = strings.words
        return SettingsPage(id: .shortcuts, title: s(.init("Shortcuts", comment: "The name of the Shortcuts pane of Settings, which holds the keyboard shortcuts, in its sidebar and its window’s title.")), symbolName: "keyboard",
            keywords: k(.init("keyboard, hotkey, key", comment: "Search words for the Shortcuts pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")), groups: [
            SettingsPage.Group(id: "shortcuts.keys", content: .rows([
                SettingsPage.Row(
                    "shortcuts.search", s(.init("Search \(LocalizedText.appName)", comment: "In Settings, Shortcuts: the label of the keyboard shortcut that opens the app’s timeline and search. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")),
                    keywords: k(.init("hotkey, keyboard, open, timeline, overlay", comment: "Search words for the shortcut that opens the timeline in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .shortcut(get: { preferences.timelineShortcut }, set: { preferences.timelineShortcut = $0 }, default: .defaultTimeline)
                ),
                SettingsPage.Row(
                    "shortcuts.marker", s(.init("Add Marker", comment: "A command that adds a marker at the moment shown, to find it again.")),
                    keywords: k(.init("hotkey, keyboard, bookmark, flag, mark", comment: "Search words for the shortcut Add Marker in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .shortcut(get: { preferences.markerShortcut }, set: { preferences.markerShortcut = $0 }, default: .defaultMarker)
                ),
            ])),
            SettingsPage.Group(id: "shortcuts.scroll", content: .rows([
                SettingsPage.Row(
                    "shortcuts.scroll", s(.init("Use Control + Option + Scroll to open \(LocalizedText.appName)", comment: "In Settings, Shortcuts: a switch. While it is on, scrolling while holding the Control and Option keys opens the app’s timeline. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")),
                    searchTitle: s(.init("Open with Scroll", comment: "In Settings, Shortcuts: the short name of the switch that opens the app by scrolling while holding Control and Option, shown as a search result.")),
                    keywords: k(.init("trackpad, mouse, gesture, wheel", comment: "Search words for the switch Open with Scroll in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.opensWithScrollGesture }) { isOn, _ in preferences.opensWithScrollGesture = isOn }
                ),
            ])),
        ])
    }
}
