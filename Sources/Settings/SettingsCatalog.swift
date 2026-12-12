import AppKit
import OSLog

/// What Settings holds: the panes, each as groups of rows, declared once. The window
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
    /// How far the recordings are prepared for search, read while the Search pane is shown.
    let readiness: SearchReadinessReader

    init(services: AppServices, strings: SettingsStrings = .app, apps: AppCatalog = .shared) {
        self.services = services
        self.strings = strings
        self.apps = apps
        readiness = SearchReadinessReader(clock: services.clock) { [services] in try? await services.indexingProgress() }
        pages = [general, search, shortcuts, screen, appsAndWindows, audio, keyboardAndClicks, clipboard, nowPlaying, otherDevices, about]
    }

    /// The headings of the sidebar's sections.
    var headings: [SettingsPage.Section: String] {
        [
            .recording: strings(.init("settings.section.recording", defaultValue: "Recording", comment: "In the sidebar of the Settings window: the heading over the panes of what the app records, one for each source: the screen, apps and windows, audio, and so on.")),
            .about: LocalizedText.appName,
        ]
    }

    func page(_ id: SettingsPage.ID) -> SettingsPage {
        pages.first { $0.id == id }!
    }

    // MARK: - Search

    /// The panes and the rows declared in them, as entries of the search index.
    var entries: [SettingsSearchIndex.Entry] {
        places.flatMap { page, subpage in
            // A page that a row opens is found by that row.
            (subpage == nil ? [SettingsSearchIndex.Entry(destination: SettingsDestination(page.id), title: page.title, keywords: page.keywords, page: page.title)] : [])
                + page.groups.flatMap { group -> [SettingsSearchIndex.Entry] in
                    let own = group.keywords.flatMap { keywords in
                        group.title.map { SettingsSearchIndex.Entry(destination: SettingsDestination(page.id, row: group.id, subpage: subpage), title: $0, keywords: keywords, page: page.title) }
                    }
                    return [own].compactMap { $0 } + group.content.declaredRows.compactMap { entry(for: $0, in: group, of: page, subpage: subpage) }
                }
        }
    }

    /// The panes, and the pages of Settings' own that their rows open.
    private var places: [(page: SettingsPage, subpage: SettingsSubpage?)] {
        var places: [(page: SettingsPage, subpage: SettingsSubpage?)] = pages.map { ($0, nil) } + [(devices, .devices)]
        if let acknowledgments {
            places.append((AcknowledgmentsPages.list(acknowledgments, strings: strings), .acknowledgments))
        }
        return places
    }

    /// The acknowledgments in the app's resources, read when first asked for.
    private(set) lazy var acknowledgments: Acknowledgments? = {
        do {
            return try Acknowledgments.load()
        } catch {
            Logger(subsystem: "Settings", category: "SettingsCatalog").fault("The acknowledgments could not be read: \(String(describing: error), privacy: .public)")
            return nil
        }
    }()

    /// A page that a row opens, as Settings declares it; `nil` for one that is not a
    /// declared page, or not there.
    func page(_ subpage: SettingsSubpage) -> SettingsPage? {
        switch subpage {
        case .devices: devices
        case .acknowledgments: acknowledgments.map { AcknowledgmentsPages.list($0, strings: strings) }
        case .component(let id): acknowledgments.flatMap { all in all.component(id).map { AcknowledgmentsPages.component($0, in: all, strings: strings) } }
        case .license: nil
        }
    }

    /// The rows that come from data, read now: the apps, the devices.
    func loadedEntries() async -> [SettingsSearchIndex.Entry] {
        var entries: [SettingsSearchIndex.Entry] = []
        for (page, subpage) in places {
            for group in page.groups {
                switch group.content {
                case .rows, .header:
                    break
                case .loaded(let read, _):
                    entries += await read().compactMap { entry(for: $0, in: group, of: page, subpage: subpage) }
                case .apps(let list, _):
                    let chosen = list.chosen()
                    entries += chosen.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: list.rowPrefix + $0), title: list.icons.name(for: $0), keywords: [$0],
                            group: list.title ?? group.title, page: page.title
                        )
                    }
                    // An app that is not on the list is found too, as the command that adds it: the
                    // sheet opens with the app selected.
                    guard let addTitle = list.addTitle else { break }
                    let known = Set(chosen.map { $0.lowercased() } + [Bundle.main.bundleIdentifier?.lowercased()].compactMap { $0 })
                    entries += await list.icons.applications().filter { !known.contains($0.bundleID.lowercased()) }.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: list.addRowID($0.bundleID)), title: addTitle($0.name), keywords: [$0.name, $0.bundleID],
                            group: list.title ?? group.title, page: page.title
                        )
                    }
                }
            }
        }
        return entries
    }

    /// A row as search finds it: by its search title when it has one, its label then among
    /// what else is said of it. `nil` for a row that only informs.
    private func entry(for row: SettingsPage.Row, in group: SettingsPage.Group, of page: SettingsPage, subpage: SettingsSubpage? = nil) -> SettingsSearchIndex.Entry? {
        guard row.isSearchable else { return nil }
        return SettingsSearchIndex.Entry(
            destination: SettingsDestination(page.id, row: row.id, subpage: subpage), title: row.searchTitle ?? row.title, keywords: row.keywords, group: group.title,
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
        // dimmed and keeps its value; the Notifications row under it says so, with the
        // button that allows them. While the user has not decided, the switch can be used:
        // the system's request comes at the first pause.
        var reminder = SettingsPage.Row(
            "general.reminder", s(.init("Remind me after recording has been paused for an hour", comment: "In Settings, General: a switch that sends a notification once recording has been paused for an hour.")), searchTitle: s(.init("Pause Reminder", comment: "In Settings, General: the short name of the switch that reminds the user after recording has been paused for an hour, shown as a search result.")),
            keywords: k(.init("notification, pause, resume, alert, reminder", comment: "Search words for the pause reminder in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.remindsWhenPaused }) { isOn, _ in preferences.remindsWhenPaused = isOn }
        )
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
        var local = SettingsPage.Row("general.local", s(.init("Recordings are stored locally and never leave this Mac.", comment: "In Settings, General: a note at the top of the pane.")))
        // It says something and sets nothing.
        local.isSearchable = false
        var excluded = SettingsPage.AppList(
            rowPrefix: "general.excludedApps.", chosen: { preferences.excludedBundleIDs },
            add: { preferences.excludedBundleIDs.formUnion($0) }, remove: { preferences.excludedBundleIDs.subtract($0) }, isEnabled: { true },
            empty: s(Self.noApps), prompt: s(.init("Select apps to exclude from recordings.", comment: "In Settings, General: the sentence at the top of the sheet that adds apps to the list of excluded apps.")),
            addTitle: { name in s(.init("Exclude \(LocalizedText.quoted(name))…", comment: "In Settings’ search: the result for an app that is not excluded, which opens the sheet that adds apps to Excluded Apps with that app selected. The placeholder is the app’s name in quotation marks.")) },
            icons: apps, strings: strings
        )
        excluded.ask = system.ask
        excluded.didAdd = { [services, apps, strings] window, added in
            Task { await Self.offerToDeleteRecordings(of: added, services: services, apps: apps, strings: strings, window: window) }
        }
        return SettingsPage(id: .general, title: s(.init("General", comment: "The name of the General pane of Settings, in its sidebar and its window’s title.")), symbolName: "gearshape", groups: [
            SettingsPage.Group(id: "general.local", content: .rows([local])),
            SettingsPage.Group(id: "general.application", content: .rows([
                SettingsPage.Row(
                    "general.login", s(.init("Open at Login", comment: "In Settings, General: a switch that opens the app when the user logs in.")), keywords: k(.init("startup, start, launch, boot, login items, autostart", comment: "Search words for the switch Open at Login in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: system.opensAtLogin) { isOn, view in
                        do {
                            try system.setOpensAtLogin(isOn)
                        } catch {
                            guard let window = view.window else { return }
                            Task { _ = await system.ask(NSAlert(error: error), window) }
                        }
                    }
                ),
                SettingsPage.Row(
                    "general.dock", s(.init("Show in Dock", comment: "In Settings, General: a switch that shows the app’s icon in the Dock.")), keywords: k(.init("icon, app switcher, menu bar", comment: "Search words for the switch Show in Dock in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.showsInDock }) { isOn, _ in preferences.showsInDock = isOn }
                ),
            ])),
            SettingsPage.Group(id: "general.reminder", content: .rows([reminder, permissionRow(.notifications, id: "general.reminder.\(Permission.notifications.rawValue)")])),
            SettingsPage.Group(
                id: Self.excludedAppsGroup, title: s(.init("Excluded Apps", comment: "In Settings, General: the title of the list of apps that are left out of everything the app records.")),
                description: s(.init(
                    "\(LocalizedText.appName) leaves these apps out of what it records: their windows, their sound, what you do in them, and the microphone while they use it. Earlier recordings are kept.",
                    comment: "In Settings, General: the description over the list of excluded apps. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                )),
                content: .apps(excluded),
                keywords: k(.init("exclude, hide, block, ignore, private, privacy, incognito, apps, windows", comment: "Search words for the list of excluded apps in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
            SettingsPage.Group(
                id: "general.privateBrowsing", title: s(Self.privateBrowsing),
                content: .rows([
                    SettingsPage.Row(
                        "general.privateBrowsing", s(.init("Don’t record private browsing windows", comment: "In Settings, General: a switch that leaves private browsing windows out of what the app records.")),
                        searchTitle: s(Self.privateBrowsing),
                        note: s(.init("While a browser has a private window open, none of its sound or media is recorded.", comment: "In Settings, General: the note under the switch that leaves private browsing windows out of recordings. The system gives sound and what plays by app, not by window.")),
                        keywords: k(.init("private, incognito, privacy, browser, window, guest", comment: "Search words for the switch that leaves private browsing windows out of recordings in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .toggle(isOn: { preferences.leavesOutPrivateWindows }) { isOn, _ in preferences.leavesOutPrivateWindows = isOn }
                    ),
                ])
            ),
            SettingsPage.Group(
                id: "general.privateBrowsers",
                description: s(.init(
                    "\(LocalizedText.appName) asks these browsers which of their windows are private. A browser has to allow it in \(SystemSettingsNames.automation ?? SystemSettingsNames.systemSettings); until then, its private windows are recorded.",
                    comment: "In Settings, General: the description over the list of browsers that the app asks which windows are private. The first placeholder is the app’s name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder. The second is the name of the Automation list in System Settings, where the user lets the app control another app."
                )),
                content: .loaded({ [services, strings] in Self.privateBrowserRows(services: services, strings: strings) }, empty: nil)
            ),
            SettingsPage.Group(id: "general.agents", title: s(.init("Agents", comment: "In Settings, General: the title of the group of settings about AI agents that read the recordings.")), content: .rows([
                SettingsPage.Row(
                    "general.agents", AgentServer.allowTitle, searchTitle: s(.init("External Agents", comment: "In Settings, General: the short name of the switch that lets AI agents on this Mac read the recordings, shown as a search result.")),
                    note: s(.init(
                        "Any app on this Mac that connects can read the pictures, typed text and transcripts \(LocalizedText.appName) recorded, except of apps you excluded. An agent may send what it reads elsewhere.",
                        comment: "In Settings, General: the note under the switch that lets AI agents on this Mac read the recordings. It says plainly that any app that connects can read pictures of the screen, typed text and transcripts, and that an agent may send them to other computers. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    keywords: k(.init("MCP, Model Context Protocol, AI, assistant, server, tools", comment: "Search words for the switch that lets AI agents read the recordings in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.allowsAgents }) { isOn, _ in preferences.allowsAgents = isOn }
                ),
                command,
            ])),
        ] + storageGroups, refreshes: [(.permissionsDidChange, monitor), (.libraryDidDeleteRecordings, nil), (.privateBrowsersDidChange, services.privateWindows)], willAppear: { [services] in
            monitor.check()
            services.privateWindows.controlMayHaveChanged()
        })
    }

    private static let privateBrowsing = LocalizedStringResource("Private Browsing", comment: "In Settings, General: the title of the group about private browsing windows, and the short name of its switch, shown as a search result.")

    /// A row for each browser installed that tells its private windows apart: its name and,
    /// once it has run since the app started (the system says nothing of a browser that does
    /// not run), whether the user lets the app ask it, and while not, the button that asks for
    /// it or opens where it is given.
    private static func privateBrowserRows(services: AppServices, strings s: SettingsStrings) -> [SettingsPage.Row] {
        let monitor = services.permissions
        let privateWindows = services.privateWindows
        return privateWindows.coveredBrowsers.map { browser, control in
            var row = SettingsPage.Row("general.privateBrowsers.\(browser.bundleID)", browser.name, control: .state {
                let allow = SettingsPage.Action(title: s(.init("Allow…", comment: "In Settings: a button beside a permission that is not given, which asks for it or opens where it is given."))) { _ in
                    Task { @MainActor in
                        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleID)
                        // The system asks once; after that the user allows it in System Settings.
                        if control == .notDecided, let process = processes.first {
                            await monitor.askToControl(process.processIdentifier)
                            privateWindows.controlMayHaveChanged()
                        } else {
                            monitor.openControlSettings()
                        }
                    }
                }
                return switch control {
                case nil:
                    SettingsPage.State()
                case .allowed?, .limited?:
                    SettingsPage.State(value: s(.init("Allowed", comment: "In Settings: beside a permission’s name, when the user has given it.")))
                case .refused?:
                    SettingsPage.State(
                        symbol: ("exclamationmark.triangle.fill", .systemOrange),
                        value: s(.init("Not Allowed", comment: "In Settings: beside a permission’s name, when the user has not given it.")), actions: [allow]
                    )
                case .notDecided?:
                    SettingsPage.State(value: s(.init("Not Asked", comment: "In Settings: beside a permission’s name, when macOS has not asked the user about it yet.")), actions: [allow])
                }
            })
            // A browser is found by its name, under Private Browsing, where it is allowed.
            row.keywords = [browser.bundleID]
            return row
        }
    }

    /// What a list of apps says while it is empty.
    private static let noApps = LocalizedStringResource("No Apps", comment: "In Settings, what a list of apps the user chose shows when it is empty.")

    private static let deleteAllRecordingsTitle = LocalizedStringResource("Delete All Recordings", comment: "In Settings, General: the button of the alert that deletes all recordings, and the name search shows for the row whose button asks first.")

    /// What plays on the Mac, by the name macOS gives it.
    private static let nowPlaying = LocalizedStringResource("Now Playing", comment: "What was playing on the Mac, by the name macOS gives it in Control Center: a kind of activity that could not be recorded or read for a stretch, and the name of the pane of Settings that holds its switch.")

    /// The group of General that lists the excluded apps.
    static let excludedAppsGroup = "general.excludedApps"

    // MARK: - Recording

    /// What a page of a source says first, in one or two lines: what the source records.
    private func about(_ id: String, _ text: String) -> SettingsPage.Group {
        var row = SettingsPage.Row(id, text)
        // It says something and sets nothing: the page is found by its words.
        row.isSearchable = false
        return SettingsPage.Group(id: id, content: .rows([row]))
    }

    /// The switch of a source of recording, which stops it at once while it is off.
    private func recordingSwitch(_ source: RecordingSwitch, id: String, title: String, note: String? = nil, keywords: [String] = []) -> SettingsPage.Row {
        let preferences = services.preferences
        return SettingsPage.Row(
            id, title, note: note, keywords: keywords,
            control: .toggle(isOn: { preferences.records(source) }) { isOn, _ in preferences.setRecords(source, isOn) }
        )
    }

    /// A group of the permissions a source needs, under the heading System Settings gives them.
    private func permissionsGroup(_ id: String, _ permissions: [Permission]) -> SettingsPage.Group {
        SettingsPage.Group(
            id: id, title: strings(.init("Permissions", comment: "In Settings: the title of the group of the permissions of macOS that a page’s source of recording needs.")),
            content: .rows(permissions.map { permissionRow($0, id: "\(id).\($0.rawValue)") })
        )
    }

    private var screen: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        return SettingsPage(
            id: .screen, title: s(.init("settings.screen", defaultValue: "Screen", comment: "The name of the Screen pane of Settings, which holds the settings of the pictures of the screen the app takes, in its sidebar and its window’s title.")),
            symbolName: "display", section: .recording,
            keywords: k(.init("pictures, screenshots, capture, display, monitor", comment: "Search words for the Screen pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("screen.about", s(.init("Takes pictures of the screen, which you can scroll back through and search by the text and things in them.", comment: "In Settings, Screen: the line at the top of the pane that says what the source records."))),
                SettingsPage.Group(id: "screen.switch", content: .rows([
                    recordingSwitch(.screen, id: "screen.records", title: s(.init("Record Screen", comment: "In Settings, Screen: a switch that turns the pictures of the screen on and off. While it is off, the rest of the recording goes on.")),
                                    keywords: k(.init("pictures, screenshots, off, stop", comment: "Search words for the switch Record Screen in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                permissionsGroup("screen.permissions", [.screenRecording]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    private var appsAndWindows: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        var always = SettingsPage.Row("appsAndWindows.always", s(.init("The app and window in front are always recorded while recording is on.", comment: "In Settings, Apps & Windows: a line that says the app and window in front are recorded whatever the switches say, as long as recording is on.")))
        always.isSearchable = false
        return SettingsPage(
            id: .appsAndWindows, title: s(.init("Apps & Windows", comment: "The name of the Apps & Windows pane of Settings, which holds the settings of what the app records of apps and windows, in its sidebar and its window’s title.")),
            symbolName: "macwindow", section: .recording,
            keywords: k(.init("app, window, title, website, browser, address, text, focus", comment: "Search words for the Apps & Windows pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("appsAndWindows.about", s(.init("Records the app and window in front, the titles of windows, the websites open in them and the text of windows.", comment: "In Settings, Apps & Windows: the line at the top of the pane that says what the source records."))),
                SettingsPage.Group(id: "appsAndWindows.switches", content: .rows([
                    always,
                    recordingSwitch(.windowText, id: "appsAndWindows.windowText", title: s(.init("Record Window Text", comment: "In Settings, Apps & Windows: a switch that turns the recording of the text of the window in front, and of what is selected in it, on and off.")),
                                    note: s(.init("The text of the window in front and what you select in it.", comment: "In Settings, Apps & Windows: the note under the switch Record Window Text.")),
                                    keywords: k(.init("text, selection, read, accessibility", comment: "Search words for the switch Record Window Text in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                permissionsGroup("appsAndWindows.permissions", [.accessibility]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    private var audio: SettingsPage {
        let preferences = services.preferences
        let monitor = services.permissions
        let s = strings, k = strings.words
        let apps = apps
        let recording = SettingsPage.Row(
            "audio.recording", s(.init("settings.audioRecording", defaultValue: "Audio Recording", comment: "In Settings, Audio: the switch that turns audio recording on and off: the recording of the sound the Mac plays and of what the microphone hears. The same name as the switch in the app’s menu.")),
            keywords: k(.init("record audio, sound, microphone, on, off", comment: "Search words for the switch Audio Recording in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.audioRecording != .off }) { isOn, _ in preferences.audioRecording = isOn ? .on : .off }
        )
        let suggestion = SettingsPage.Row(
            "audio.suggestion", s(.init("Suggest recording audio when an app uses the microphone", comment: "In Settings, Audio: a switch. While it is on, the app offers to record audio when another app starts to use the microphone.")),
            searchTitle: s(.init("Audio Recording Suggestions", comment: "In Settings, Audio: the short name of the switch that offers to record audio when an app uses the microphone, shown as a search result.")),
            note: s(.init("Not for the apps in the list below.", comment: "In Settings, Audio: the note under the switch that suggests recording audio; the list under it holds the apps for which it is not suggested.")),
            keywords: k(.init("microphone, call, meeting, offer, suggest, sound, record audio", comment: "Search words for the switch that offers to record audio in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.suggestsAudioRecording }) { isOn, _ in preferences.suggestsAudioRecording = isOn }
        )
        // The apps the user answered "Don’t Suggest" for, and those added here. While the
        // suggestion is off the list cannot be changed and keeps its apps.
        var notSuggested = SettingsPage.AppList(
            rowPrefix: "audio.notSuggested.", chosen: { preferences.audioNotSuggestedBundleIDs },
            add: { preferences.audioNotSuggestedBundleIDs.formUnion($0) }, remove: { preferences.audioNotSuggestedBundleIDs.subtract($0) },
            isEnabled: { preferences.suggestsAudioRecording }, empty: s(Self.noApps),
            prompt: s(.init("Select apps to stop audio recording suggestions for.", comment: "In Settings, Audio: the sentence at the top of the sheet that adds apps to the list under Don’t Suggest Recording For.")),
            icons: apps, strings: strings,
            title: s(.init("Don’t Suggest Recording For", comment: "In Settings, Audio: the name of the list of apps for which the app no longer suggests recording audio, read by VoiceOver."))
        )
        notSuggested.ask = services.settingsSystem.ask
        return SettingsPage(
            id: .audio, title: s(.init("settings.audio", defaultValue: "Audio", comment: "The name of the Audio pane of Settings, which holds the settings about recording audio, in its sidebar and its window’s title.")), symbolName: "waveform",
            section: .recording,
            keywords: k(.init("sound, microphone, recording, transcription, speech, privacy, local", comment: "Search words for the Audio pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("audio.about", s(.init("Audio recording records the sound your Mac plays and what the microphone hears while it is on. What is said is transcribed on this Mac for search.", comment: "In Settings, Audio: the line at the top of the pane that says what audio recording is."))),
                SettingsPage.Group(id: "audio.switch", content: .rows([recording])),
                // The switch and the apps it leaves out, in one plate under one title, as System
                // Settings shows a switch with its own list.
                SettingsPage.Group(
                    id: "audio.suggestion", title: s(.init("Recording Suggestions", comment: "In Settings, Audio: the title of the group with the switch that suggests recording audio when an app uses the microphone, and the list of apps it is not suggested for.")),
                    footer: s(.init("Follow the laws on recording other people where you and they are.", comment: "In Settings, Audio: a note under the switch that suggests recording audio.")),
                    content: .apps(notSuggested, above: [suggestion])
                ),
                permissionsGroup("audio.permissions", [.microphone, .systemAudio]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    private var keyboardAndClicks: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        return SettingsPage(
            id: .keyboardAndClicks, title: s(.init("Keyboard & Clicks", comment: "The name of the Keyboard & Clicks pane of Settings, which holds the settings of what the app records of typing and clicking, in its sidebar and its window’s title.")),
            symbolName: "cursorarrow.click.2", section: .recording,
            keywords: k(.init("typing, typed text, keys, clicks, mouse, trackpad, input", comment: "Search words for the Keyboard & Clicks pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("keyboardAndClicks.about", s(.init("Records what you type and the buttons and links you click, and shows them in a moment’s info.", comment: "In Settings, Keyboard & Clicks: the line at the top of the pane that says what the source records. A moment’s info is the panel that tells what was done at a moment of the recording."))),
                SettingsPage.Group(id: "keyboardAndClicks.switch", content: .rows([
                    recordingSwitch(.typedText, id: "keyboardAndClicks.typedText", title: s(.init("Record Typed Text", comment: "In Settings, Keyboard & Clicks: a switch that turns the recording of what the user types on and off.")),
                                    keywords: k(.init("typing, keys, keyboard, text", comment: "Search words for the switch Record Typed Text in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                permissionsGroup("keyboardAndClicks.permissions", [.accessibility]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    private var clipboard: SettingsPage {
        let s = strings, k = strings.words
        return SettingsPage(
            id: .clipboard, title: s(.init("settings.clipboard", defaultValue: "Clipboard", comment: "The name of the Clipboard pane of Settings, which holds the settings of what the app records of what the user copies, in its sidebar and its window’s title.")),
            symbolName: "list.clipboard", section: .recording,
            keywords: k(.init("copy, paste, pasteboard", comment: "Search words for the Clipboard pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("clipboard.about", s(.init("Records the text you copy, and from which app.", comment: "In Settings, Clipboard: the line at the top of the pane that says what the source records."))),
                SettingsPage.Group(id: "clipboard.switch", content: .rows([
                    recordingSwitch(.clipboard, id: "clipboard.records", title: s(.init("Record Clipboard", comment: "In Settings, Clipboard: a switch that turns the recording of what the user copies on and off.")),
                                    keywords: k(.init("copied text, copied files, pasteboard history", comment: "Search words for the switch Record Clipboard in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
            ]
        )
    }

    private var nowPlaying: SettingsPage {
        let s = strings, k = strings.words
        let activity = services.activity
        var unreadable = SettingsPage.Row(
            "nowPlaying.unreadable", s(.init("Now Playing can’t be read on this version of macOS.", comment: "In Settings, Now Playing: a warning that the app can’t read what is playing on the Mac. Now Playing is the name macOS gives it in Control Center.")),
            keywords: k(.init("music, media", comment: "Search words for the warning that Now Playing can’t be read in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        )
        unreadable.symbol = ("exclamationmark.triangle.fill", nil)
        return SettingsPage(
            id: .nowPlaying, title: s(Self.nowPlaying), symbolName: "play.circle", section: .recording,
            keywords: k(.init("music, podcast, video, media, song, playing", comment: "Search words for the Now Playing pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("nowPlaying.about", s(.init("Records what plays on this Mac, as Now Playing in Control Center shows it: the title, the artist and the app.", comment: "In Settings, Now Playing: the line at the top of the pane that says what the source records. Now Playing is the name macOS gives it in Control Center."))),
                SettingsPage.Group(id: "nowPlaying.switch", content: .rows([
                    recordingSwitch(.nowPlaying, id: "nowPlaying.records", title: s(.init("Record Now Playing", comment: "In Settings, Now Playing: a switch that turns the recording of what plays on the Mac on and off. Now Playing is the name macOS gives it in Control Center.")),
                                    keywords: k(.init("music, media, off, stop", comment: "Search words for the switch Record Now Playing in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                ])),
                // What the app cannot read on this Mac, whatever is allowed.
                SettingsPage.Group(id: "nowPlaying.unreadable", content: .loaded({ activity.canReadNowPlaying ? [] : [unreadable] }, empty: nil)),
            ]
        )
    }

    private var otherDevices: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        return SettingsPage(
            id: .otherDevices, title: s(.init("Other Devices", comment: "The name of the Other Devices pane of Settings, which holds the settings of the activity macOS reports from the user’s other devices, in its sidebar and its window’s title.")),
            symbolName: "laptopcomputer.and.iphone", section: .recording,
            keywords: k(.init("iPhone, iPad, Mac, Apple Watch, import, Biome, activity", comment: "Search words for the Other Devices pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("otherDevices.about", s(.init("macOS reports what you do on your devices signed in to your Apple Account: the apps you use, what plays and when the screen is on.", comment: "In Settings, Other Devices: the line at the top of the pane that says what macOS reports of the user’s other devices."))),
                SettingsPage.Group(id: "otherDevices.switch", content: .rows([
                    recordingSwitch(.reportedActivity, id: "otherDevices.import", title: s(.init("Import Activity from Other Devices", comment: "In Settings, Other Devices: a switch that turns on and off the import of the activity macOS reports from the user’s other devices.")),
                                    keywords: k(.init("import, iPhone, iPad, Biome, sync", comment: "Search words for the switch Import Activity from Other Devices in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                    SettingsPage.Row(
                        "otherDevices.devices", s(.init("Devices", comment: "In Settings, Other Devices: the row that opens the list of the user’s other devices, where each can be given a name.")),
                        keywords: k(.init("iPhone, iPad, Mac, Apple Watch, name, rename", comment: "Search words for the list of devices in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .subpage(.devices)
                    ),
                ])),
                permissionsGroup("otherDevices.permissions", [.fullDiskAccess]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    /// A permission's row: its name in System Settings, what it is for, whether it is
    /// allowed, and, while it is not, the button that asks for it or opens where it is given.
    /// It is on the page of the source that needs it, and the same permission on two pages
    /// is the same row in each.
    private func permissionRow(_ permission: Permission, id: String) -> SettingsPage.Row {
        let monitor = services.permissions, ask = services.settingsSystem.ask
        let s = strings
        var row = SettingsPage.Row(
            id, permission.settingsPlace,
            note: LocalizedText.sentences([permission.purpose, permission.advice(in: monitor.state(of: permission))].compactMap { $0 }),
            keywords: permissionKeywords(permission),
            control: .state {
                switch monitor.state(of: permission) {
                case .allowed:
                    return SettingsPage.State(value: s(.init("Allowed", comment: "In Settings: beside a permission’s name, when the user has given it.")))
                case .limited:
                    // Allowed, but not shown as they arrive: the button opens the app's page in
                    // Notifications, where they are shown on the desktop.
                    return SettingsPage.State(
                        value: s(.init("Allowed", comment: "In Settings: beside a permission’s name, when the user has given it.")),
                        actions: [SettingsPage.Action(title: s(.init("notifications.options", defaultValue: "Options…", comment: "In Settings: a button beside Notifications while they are allowed but not shown on the desktop; it opens the app’s page in the Notifications settings, as the Options menu of a notification does."))) { _ in monitor.allow(permission) }]
                    )
                case .refused:
                    return SettingsPage.State(
                        symbol: ("exclamationmark.triangle.fill", .systemOrange),
                        value: s(.init("Not Allowed", comment: "In Settings: beside a permission’s name, when the user has not given it.")),
                        actions: [Self.allow(permission, monitor: monitor, ask: ask, strings: s)]
                    )
                case .notDecided:
                    return SettingsPage.State(
                        value: s(.init("Not Asked", comment: "In Settings: beside a permission’s name, when macOS has not asked the user about it yet.")),
                        actions: [Self.allow(permission, monitor: monitor, ask: ask, strings: s)]
                    )
                }
            }
        )
        // Notifications that are not shown on the desktop are said only while they are not.
        row.noteVaries = true
        return row
    }

    /// The words a permission's row is found by.
    private func permissionKeywords(_ permission: Permission) -> [String] {
        let k = strings.words
        return switch permission {
        case .screenRecording: k(.init("privacy, security, access, allow, permission, capture, screenshot, screen", comment: "Search words for the Screen Recording permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .accessibility: k(.init("privacy, security, access, allow, permission, keyboard, typing, clicks, accessibility", comment: "Search words for the Accessibility permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .microphone: k(.init("privacy, security, access, allow, permission, mic, audio, sound, voice", comment: "Search words for the Microphone permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .systemAudio: k(.init("privacy, security, access, allow, permission, sound, audio, speaker", comment: "Search words for the System Audio Recording permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .fullDiskAccess: k(.init("privacy, security, access, allow, permission, files, folders, devices", comment: "Search words for the Full Disk Access permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .contacts: k(.init("privacy, security, access, allow, permission, people, names, address book", comment: "Search words for the Contacts permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .notifications: k(.init("privacy, security, access, allow, permission, alerts, banner, reminder", comment: "Search words for the Notifications permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        }
    }

    /// The pane and row where a permission is given: the first page of a source that needs it.
    static func destination(of permission: Permission) -> SettingsDestination {
        let (page, group): (SettingsPage.ID, String) = switch permission {
        case .screenRecording: (.screen, "screen.permissions")
        case .accessibility: (.appsAndWindows, "appsAndWindows.permissions")
        case .microphone, .systemAudio: (.audio, "audio.permissions")
        case .fullDiskAccess: (.otherDevices, "otherDevices.permissions")
        case .contacts: (.search, "search.people")
        case .notifications: (.general, "general.reminder")
        }
        return SettingsDestination(page, row: "\(group).\(permission.rawValue)")
    }

    /// Allowing shows the system's request where it still shows one, else the list in
    /// System Settings.
    private static func allow(_ permission: Permission, monitor: PermissionMonitor, ask: @escaping SettingsSystem.Ask, strings s: SettingsStrings) -> SettingsPage.Action {
        SettingsPage.Action(title: s(.init("Allow…", comment: "In Settings: a button beside a permission that is not given, which asks for it or opens where it is given."))) { view in
            // The system has no request for Full Disk Access: the user adds the app to a list,
            // so the steps are said before the list opens.
            guard permission == .fullDiskAccess, let window = view.window else { return monitor.allow(permission) }
            let alert = NSAlert()
            alert.messageText = s(.init("Allow Full Disk Access in System Settings", comment: "The title of the alert shown before System Settings opens where Full Disk Access is given."))
            alert.informativeText = Permission.fullDiskAccessSteps
            alert.addButton(withTitle: s(.init("Open System Settings", comment: "The button of an alert that opens System Settings where a permission is given.")))
            alert.addButton(withTitle: s(.cancel))
            Task { if await ask(alert, window) == .alertFirstButtonReturn { monitor.allow(permission) } }
        }
    }

    // MARK: - Excluded apps

    /// Offers to delete what was recorded of apps just excluded, when there is any. Keeping
    /// it is the default: excluding an app says nothing of its earlier recordings. Open chunks
    /// are sealed first, so that no frame is left for being written; what can't be deleted is
    /// said, with the offer to try again.
    static func offerToDeleteRecordings(of bundleIDs: [String], services: AppServices, apps: AppCatalog, strings s: SettingsStrings, window: NSWindow) async {
        // What was recorded of the apps before they were excluded is written first, so that
        // the count holds it: events and states the log still holds, and frames being saved.
        await services.activity.settle()
        await services.capture.sealForViewing()
        // An app taken off the list meanwhile (Undo) is recorded again, and is not offered.
        let bundleIDs = Self.stillExcluded(bundleIDs, preferences: services.preferences)
        guard !bundleIDs.isEmpty else { return }
        // A count that fails offers all the same: the deletion says what it could not do.
        if let count = try? await services.library.recordingsCount(ofApps: Set(bundleIDs)), count == .zero { return }
        await askToDeleteRecordings(of: bundleIDs, services: services, apps: apps, strings: s, window: window)
    }

    /// The apps of `bundleIDs` that are excluded now.
    private static func stillExcluded(_ bundleIDs: [String], preferences: Preferences) -> [String] {
        let excluded = Set(preferences.excludedBundleIDs.map { $0.lowercased() })
        return bundleIDs.filter { excluded.contains($0.lowercased()) }
    }

    /// The offer of `offerToDeleteRecordings`, whatever the library holds of the apps.
    static func askToDeleteRecordings(of bundleIDs: [String], services: AppServices, apps: AppCatalog, strings s: SettingsStrings, window: NSWindow) async {
        let ask = services.settingsSystem.ask
        let names = bundleIDs.map { LocalizedText.quoted(apps.name(for: $0)) }.formatted(.list(type: .and))
        let offer = NSAlert()
        offer.messageText = s(.init("Delete earlier recordings of \(names)?", comment: "In Settings, General: the title of the alert shown after apps were added to Excluded Apps, which offers to delete what was recorded of them. The placeholder is the apps’ names, each in quotation marks, as a list: “Safari” and “Mail”."))
        offer.informativeText = bundleIDs.count == 1
            ? s(.init(
                "Pictures of the screen taken while the app was in front will be deleted, with their text and markers, and so will what the app played and what you typed, clicked and copied in it. Pictures that show it behind another app or on another display, its sound, and the recordings of other apps are kept. You can’t undo this action.",
                comment: "In Settings, General: the text of the alert that offers to delete what was recorded of one app just added to Excluded Apps: what goes, what stays, and that it can’t be undone."
            ))
            : s(.init(
                "Pictures of the screen taken while one of the apps was in front will be deleted, with their text and markers, and so will what the apps played and what you typed, clicked and copied in them. Pictures that show them behind another app or on another display, their sound, and the recordings of other apps are kept. You can’t undo this action.",
                comment: "In Settings, General: the text of the alert that offers to delete what was recorded of several apps just added to Excluded Apps: what goes, what stays, and that it can’t be undone."
            ))
        offer.addButton(withTitle: s(.init("settings.excludedApps.keep", defaultValue: "Keep", comment: "In Settings, General: the default button of the alert that offers to delete the earlier recordings of apps just excluded; it keeps them.")))
        offer.addButton(withTitle: s(.delete))
        offer.buttons[1].hasDestructiveAction = true
        guard await ask(offer, window) == .alertSecondButtonReturn else { return }
        // Only what was recorded while the apps were excluded can go: an app taken off the list
        // while the alert was open is kept.
        let bundleIDs = Self.stillExcluded(bundleIDs, preferences: services.preferences)
        guard !bundleIDs.isEmpty else { return }
        while true {
            await services.capture.sealForViewing()
            let problem = NSAlert()
            problem.alertStyle = .warning
            let nothingDeleted = s(.init("The Recordings Couldn’t Be Deleted", comment: "In Settings, General: the title of the alert shown when nothing of the earlier recordings of apps just excluded could be deleted."))
            do {
                let deletion = try await services.library.deleteRecordings(ofApps: Set(bundleIDs))
                NotificationCenter.default.post(name: .libraryDidDeleteRecordings, object: nil)
                guard !deletion.isComplete else { return }
                problem.messageText = deletion.deleted == .zero
                    ? nothingDeleted
                    : s(.init("Some Recordings Couldn’t Be Deleted", comment: "In Settings, General: the title of the alert shown when part of the earlier recordings of apps just excluded is still in the library after they were deleted."))
                problem.informativeText = LocalizedText.sentences(Self.reasons(deletion.problems, strings: s))
            } catch {
                Logger(subsystem: "Settings", category: "SettingsCatalog").error("The recordings of excluded apps could not be deleted: \(String(describing: error), privacy: .public)")
                problem.messageText = nothingDeleted
                problem.informativeText = s(Self.unexpectedError)
            }
            problem.addButton(withTitle: s(.ok))
            problem.addButton(withTitle: s(.init("settings.excludedApps.tryAgain", defaultValue: "Try Again", comment: "In Settings, General: the button of the alert that says part of the recordings of excluded apps couldn’t be deleted; it deletes them again.")))
            guard await ask(problem, window) == .alertSecondButtonReturn else { return }
        }
    }

    /// What an alert says of a failure whose cause the user can do nothing about; the log has the cause.
    private static let unexpectedError = LocalizedStringResource("An unexpected error occurred.", comment: "In Settings: in an alert, when an operation failed for a reason the user can do nothing about.")

    /// Why recordings are still there, a sentence each, each said once.
    static func reasons(_ problems: [AppRecordingsDeletion.Problem], strings s: SettingsStrings) -> [String] {
        var reasons = [s(.init("Some of what was recorded in the apps is still in the library.", comment: "In Settings, General: the first sentence of the alert shown when part of the earlier recordings of apps just excluded couldn’t be deleted."))]
        for problem in problems {
            let reason = switch problem {
            case .chunkBeingWritten:
                s(.init("Pictures that were still being saved are deleted when you try again.", comment: "In Settings, General: in the alert shown when part of the recordings of apps just excluded couldn’t be deleted, because pictures of the screen were still being saved."))
            case .statesStillHold:
                s(.init("Activity that hasn’t ended yet is deleted when you try again after it ends.", comment: "In Settings, General: in the alert shown when part of the recordings of apps just excluded couldn’t be deleted, because some of their activity (an open window, something still playing, activity reported by another device) has not ended yet."))
            // The library logs what failed; the user is told that it failed.
            case .chunkNotRewritten, .recordsNotDeleted, .cleanUpNotFinished, .fileNotRemoved, .remainderNotCounted:
                s(Self.unexpectedError)
            }
            if !reasons.contains(reason) { reasons.append(reason) }
        }
        return reasons
    }

    // MARK: - Storage

    /// The last groups of General: how much space the recordings take, how long they are
    /// kept, and the button that deletes them all.
    private var storageGroups: [SettingsPage.Group] {
        let services = services
        let preferences = services.preferences
        let periods = RetentionPeriod.allCases
        let s = strings, k = strings.words
        return [
            SettingsPage.Group(
                id: "general.storage", title: s(.init("Storage", comment: "In Settings, General: the title of the group that says how much disk space the recordings use and how long they are kept.")),
                content: .rows([
                    SettingsPage.Row(
                        "general.storage.used", s(.init("Disk Space Used", comment: "In Settings, General: the label of the row that shows how much disk space the recordings use.")),
                        keywords: k(.init("storage, size, usage, library, GB", comment: "Search words for the row Disk Space Used in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .value {
                            guard let statistics = try? await services.library.statistics() else { return "" }
                            let size = statistics.byteCount.formatted(.byteCount(style: .file))
                            return statistics.earliestDate.map {
                                s(.init(
                                    "\(size) (since \($0.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, capitalizationContext: .middleOfSentence))))",
                                    comment: "In Settings, General: how much disk space the recordings use, and since when. The first placeholder is the size, such as 12.4 GB; the second is the date of the earliest recording."
                                ))
                            } ?? size
                        }
                    ),
                    SettingsPage.Row(
                        "general.storage.retention", s(.init("Retention Period", comment: "In Settings, General: the label of a pop-up menu that chooses how long recordings are kept before they are deleted.")),
                        note: s(.init(
                            "Keeping recordings for less time saves space, but search can’t go back as far.",
                            comment: "In Settings, General: the note under the retention period."
                        )),
                        keywords: k(.init("keep, delete old, history, duration, how long, age, expire", comment: "Search words for the retention period in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .popUp(options: periods.map(\.title), selection: { periods.firstIndex(of: preferences.retentionPeriod) ?? 0 }) { index, view, revert in
                            Self.setRetention(periods[index], preferences: preferences, ask: services.settingsSystem.ask, strings: s, from: view, revert: revert)
                        }
                    ),
                    SettingsPage.Row(
                        "general.storage.deleteAll", s(.init("settings.recordings", defaultValue: "Recordings", comment: "In Settings, General: the label of the row whose button deletes all recordings.")),
                        searchTitle: s(Self.deleteAllRecordingsTitle),
                        keywords: k(.init("erase, reset, remove, clear, wipe, trash, delete, data", comment: "Search words for the button Delete All Recordings in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .button(title: s(.init("Delete All Recordings…", comment: "In Settings, General: a button that asks whether to delete all recordings, then deletes them.")), isDestructive: true) { view in
                            Self.deleteAllRecordings(services: services, strings: s, from: view)
                        }
                    ),
                ]),
                keywords: k(.init("disk, space, library, data", comment: "Search words for the Storage group of Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
        ]
    }

    private static func setRetention(_ period: RetentionPeriod, preferences: Preferences, ask: @escaping SettingsSystem.Ask, strings s: SettingsStrings, from view: NSView, revert: @escaping () -> Void) {
        guard period != preferences.retentionPeriod else { return }
        guard period.cutoff() != nil, let window = view.window else {
            preferences.retentionPeriod = period
            return
        }
        let alert = NSAlert()
        alert.messageText = s(.init(
            "This will delete all data older than \(period.title). Are you sure you want to proceed?",
            comment: "In Settings, General: an alert shown when a shorter retention period is chosen. The placeholder is the retention period, such as 3 months."
        ))
        alert.addButton(withTitle: s(.delete))
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        Task { if await ask(alert, window) == .alertFirstButtonReturn { preferences.retentionPeriod = period } else { revert() } }
    }

    private static func deleteAllRecordings(services: AppServices, strings s: SettingsStrings, from view: NSView) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = s(.init(
            "Are you sure you want to delete all \(LocalizedText.appName) recordings?",
            comment: "In Settings, General: an alert shown before all recordings are deleted. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
        ))
        alert.informativeText = s(.init(
            "Pictures of the screen, audio, text, transcripts, activity and markers will be deleted. Device names, settings and downloaded models are kept, and recording goes on. You can’t undo this action.",
            comment: "In Settings, General: the text of the alert shown before all recordings are deleted: what goes, what stays, and that recording continues."
        ))
        alert.addButton(withTitle: s(Self.deleteAllRecordingsTitle))
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        Task {
            guard await services.settingsSystem.ask(alert, window) == .alertFirstButtonReturn else { return }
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

    // MARK: - Search

    private var search: SettingsPage {
        let services = services, readiness = readiness
        let s = strings, k = strings.words
        let models: [(id: String, title: String, store: ModelStore, wording: ModelStatusView.Wording, keywords: [String])] = [
            (
                "search.searchModel", s(.init("Search Model", comment: "The name of the search model, which finds text by meaning: its row in Settings.")), services.searchModel, .search,
                k(.init("model, download, meaning, semantic, similar, AI", comment: "Search words for the search model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
            (
                "search.pictureModel", s(.init("Picture Model", comment: "In Settings, Search: the name of the model that finds pictures by what they show.")), services.pictureModel, .pictures,
                k(.init("model, download, image, photo, visual, AI", comment: "Search words for the picture model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
            (
                "search.rankingModel", s(.init("Ranking Model", comment: "In Settings, Search: the name of the model that puts the best results first.")), services.rerankerModel, .ranking,
                k(.init("model, download, order, relevance, best, AI", comment: "Search words for the ranking model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
            (
                "search.transcriptionModel", s(.init("Transcription Model", comment: "In Settings, Search: the name of the model that writes down what was said in recorded audio.")), services.transcriptionModel, .transcription,
                k(.init("model, download, speech, audio, voice, transcript, said, AI", comment: "Search words for the transcription model in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
        ]
        // How far the recordings are prepared: the whole, only while there is work, then each
        // kind of work, every kind always there so that no row comes or goes as the work does.
        var status = SettingsPage.Row(
            "search.status.overall", s(.init("Status", comment: "In Settings, Search: the name, in search results, of the row that shows how far the recordings are prepared for search. The row itself shows its state in place of this name.")),
            control: .progress { (readiness.readiness.value, readiness.readiness.fraction) }
        )
        // While nothing waits the group is not there: none of its rows is shown.
        let isWorking = { readiness.readiness.fraction != nil }
        status.isShown = isWorking
        // Search finds the group, not its rows.
        status.isSearchable = false
        let kinds: [(SearchReadiness.Kind, String)] = [
            (.text, s(.init("Text on Screen", comment: "In Settings, Search: a kind of work that prepares recordings for search: reading the text in pictures of the screen. Beside it is how much is left."))),
            (.speech, s(.init("Speech", comment: "In Settings, Search: a kind of work that prepares recordings for search: writing down what was said in recorded audio. Beside it is how much is left."))),
            (.words, s(.init("Search Index", comment: "In Settings, Search: a kind of work that prepares recordings for search: the index of the words of all recorded text. Beside it is how much is left."))),
            (.meaning, s(.init("Similar Wording", comment: "In Settings, Search: a kind of work that prepares recordings for search: preparing text so that search finds text with a similar meaning. Beside it is how much is left."))),
            (.pictures, s(.init("Picture Contents", comment: "In Settings, Search: a kind of work that prepares recordings for search: looking at pictures of the screen for what they show. Beside it is how much is left."))),
        ]
        let work = kinds.map { kind, title in
            var row = SettingsPage.Row("search.status.\(kind.rawValue)", title, control: .state { SettingsPage.State(value: readiness.readiness.value(of: kind)) })
            row.isShown = isWorking
            // Search finds the status as one place.
            row.isSearchable = false
            return row
        }
        return SettingsPage(id: .search, title: s(.init("settings.search", defaultValue: "Search", comment: "The name of the Search pane of Settings, which holds the models search uses and how far the recordings are prepared, in its sidebar and its window’s title.")),
            symbolName: "magnifyingglass", keywords: k(.init("models, indexing, find", comment: "Search words for the Search pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")), groups: [
                SettingsPage.Group(id: "search.models", title: s(.init("Models", comment: "In Settings, Search: the title of the group of the models that search can download.")), content: .rows(models.map { Self.modelRow($0.id, $0.title, store: $0.store, wording: $0.wording, keywords: $0.keywords, ask: services.settingsSystem.ask, strings: s) })),
                SettingsPage.Group(
                    id: "search.status", title: s(.init("Indexing", comment: "In Settings, Search: the title of the group that says how far the recordings are prepared for search: the overall status while there is work, then each kind of work.")), content: .rows([status] + work),
                    keywords: k(.init("indexing, progress, preparing, ready", comment: "Search words for the search status in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
                SettingsPage.Group(
                    id: "search.people", title: s(.init("settings.people", defaultValue: "People", comment: "In Settings, Search: the title of the group about how the app recognizes people in recordings.")),
                    description: s(.init(
                        "\(LocalizedText.appName) recognizes people in recordings by your contacts: in window titles and messages on this Mac, and in activity from your other devices.",
                        comment: "In Settings, Search: the line under the title People, over the Contacts permission. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    content: .rows([permissionRow(.contacts, id: "search.people.\(Permission.contacts.rawValue)")]),
                    keywords: k(.init("people, contacts, names, person, messages", comment: "Search words for the People group of Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
                ),
            ],
            refreshes: models.map { (.modelStateDidChange, $0.store) } + [(.searchReadinessDidChange, readiness), (.permissionsDidChange, services.permissions)],
            willAppear: { readiness.start(); services.permissions.check() }, didDisappear: { readiness.stop() }
        )
    }

    /// The button that asks whether to delete what its row names.
    private static let deleteTitle = LocalizedStringResource("Delete…", comment: "In Settings: a button that asks whether to delete what its row names, then deletes it.")

    /// A model's row: what search does with it or lacks without it, its size, how far its
    /// download has come, and the button for what can be done with it now.
    static func modelRow(
        _ id: String, _ title: String, store: ModelStore, wording: ModelStatusView.Wording, keywords: [String] = [], ask: @escaping SettingsSystem.Ask = SettingsSystem.sheet,
        strings s: SettingsStrings = .app
    ) -> SettingsPage.Row {
        let download = ByteCountFormatter.string(fromByteCount: store.package.byteCount, countStyle: .file)
        // What deleting the model gives back.
        let installed = ByteCountFormatter.string(fromByteCount: store.package.unpackedByteCount, countStyle: .file)
        let cancel = SettingsPage.Action(title: s(.cancel)) { _ in store.cancelDownload() }
        let failed = s(.init("Download Failed", comment: "In Settings, Search: what the warning symbol beside a model stands for, read by VoiceOver and shown as its help tag when the model’s download failed. A click on the symbol tells why."))
        let paused = s(.init("settings.model.paused", defaultValue: "Download Paused", comment: "In Settings, Search: what the grey circle beside a model stands for, read by VoiceOver and shown as its help tag while the model’s download waits. A click on the circle tells why."))
        let row = SettingsPage.Row(
            id, title,
            // What the model adds; why a download failed or waits is in the popover of its status.
            note: wording.purpose,
            keywords: keywords,
            control: .state {
                switch store.state {
                case .notDownloaded:
                    if let error = store.lastError {
                        SettingsPage.State(
                            symbol: ("exclamationmark.triangle.fill", nil), reason: SettingsPage.Reason(label: failed, text: ModelStatusView.shortMessage(for: error)),
                            actions: [SettingsPage.Action(title: s(.init("Try Again", comment: "In Settings, Search: the button that downloads a model again after its download failed."))) { _ in store.download() }]
                        )
                    } else {
                        SettingsPage.State(value: download, actions: [SettingsPage.Action(title: ModelStatusView.downloadTitle) { _ in store.download() }])
                    }
                case .downloading(0):
                    // Before the first byte: a spinner where the ring will be, and Cancel already.
                    SettingsPage.State(progress: .spinning(label: s(.init("settings.model.starting", defaultValue: "Starting Download", comment: "In Settings, Search: what VoiceOver reads for the spinner beside a model while its download starts and nothing has arrived yet."))), actions: [cancel])
                case .downloading(let fraction):
                    SettingsPage.State(progress: .circle(fraction), actions: [cancel])
                case .waiting(let fraction, let wait):
                    SettingsPage.State(
                        progress: .paused(fraction),
                        reason: SettingsPage.Reason(label: paused, text: {
                            switch wait {
                            case .constrainedNetwork: s(.init("Paused for Low Data Mode.", comment: "In Settings, Search: in the popover of a model’s grey circle, while its download waits because the network is in Low Data Mode, by the name macOS gives the setting."))
                            case .expensiveNetwork: s(.init("Paused to save cellular data.", comment: "In Settings, Search: in the popover of a model’s grey circle, while its download waits because the network is a cellular one."))
                            case .network, .retry: s(.init("Waiting for the network.", comment: "In Settings, Search: in the popover of a model’s grey circle, while its download waits for the network."))
                            }
                        }()),
                        actions: (wait == .constrainedNetwork || wait == .expensiveNetwork ? [SettingsPage.Action(title: ModelStatusView.resumeTitle) { _ in store.resume() }] : []) + [cancel]
                    )
                case .installing:
                    // The spinner, and the button the ready model will have, dimmed: nothing moves when it is ready.
                    SettingsPage.State(
                        progress: .spinning(label: s(.init("settings.model.preparing", defaultValue: "Preparing", comment: "In Settings, Search: what VoiceOver reads for the spinner beside a model while the downloaded model is made ready."))),
                        actions: [delete(store, wording: wording, ask: ask, strings: s, isEnabled: false)]
                    )
                case .installed:
                    SettingsPage.State(value: installed, actions: [delete(store, wording: wording, ask: ask, strings: s, isEnabled: true)])
                }
            }
        )
        return row
    }

    /// The button that asks whether to delete a model.
    private static func delete(_ store: ModelStore, wording: ModelStatusView.Wording, ask: @escaping SettingsSystem.Ask, strings s: SettingsStrings, isEnabled: Bool) -> SettingsPage.Action {
        SettingsPage.Action(title: s(deleteTitle), isDestructive: true, isEnabled: isEnabled) { view in
            delete(store, wording: wording, ask: ask, strings: s, from: view)
        }
    }

    private static func delete(_ store: ModelStore, wording: ModelStatusView.Wording, ask: @escaping SettingsSystem.Ask, strings s: SettingsStrings, from view: NSView) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = wording.deleteQuestion
        alert.informativeText = s(.init("You can download it again later.", comment: "In Settings, Search: the text of the alert shown before a downloaded model is deleted."))
        alert.addButton(withTitle: wording.deleteTitle)
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        Task { if await ask(alert, window) == .alertFirstButtonReturn { store.delete() } }
    }

    // MARK: - Devices

    /// The list of other devices, a page of Other Devices.
    var devices: SettingsPage {
        let library = services.library, apps = apps
        let s = strings
        return SettingsPage(
            id: .otherDevices, title: s(.init("Devices", comment: "In Settings, Other Devices: the row that opens the list of the user’s other devices, where each can be given a name.")),
            symbolName: "laptopcomputer.and.iphone", section: .recording,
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
                        return Self.ordered(reported.filter { $0.device.identifier == nil }).map { Self.row(for: $0, library: library, strings: s, apps: apps) }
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

    /// The devices in the order of the pane: the one used most recently first, by the day
    /// of its latest record and no closer; among those of one day, the one with the most
    /// records first. The device's number in the library settles the rest, so that no two
    /// rows change places between two readings.
    static func ordered(_ devices: [ReportedDevice], calendar: Calendar = .current) -> [ReportedDevice] {
        devices.sorted { first, second in
            let days = (calendar.startOfDay(for: first.interval.end), calendar.startOfDay(for: second.interval.end))
            if days.0 != days.1 { return days.0 > days.1 }
            if first.recordCount != second.recordCount { return first.recordCount > second.recordCount }
            return first.device.id < second.device.id
        }
    }

    /// A device's row: what macOS says it is, and under it what tells it from another of
    /// its kind (the start of the identifier the system's sync gives it, its system's build,
    /// the days and number of records reported, the apps most used on it), with the name
    /// the user gives it at the trailing edge.
    private static func row(for reported: ReportedDevice, library: Library, strings s: SettingsStrings, apps: AppCatalog) -> SettingsPage.Row {
        let device = reported.device
        let kind = MomentDescription.platformName(device.platform)
        let interval = reported.interval
        let days = Calendar.current.isDate(interval.start, inSameDayAs: interval.end)
            ? interval.start.formatted(.dateTime.month(.abbreviated).day())
            : (interval.start..<interval.end).formatted(.interval.month(.abbreviated).day())
        let records = s(.init("\(reported.recordCount) records", comment: "In Settings, Devices: how many records of a device’s activity macOS reported."))
        let build = device.systemBuild.map { s(.init("Build \($0)", comment: "In Settings, Devices: the build of the system a device runs. The placeholder is the build’s identifier, such as 24C65.")) }
        let identifier = device.syncIdentifier.map { s(.init("ID \(String($0.prefix(8)))", comment: "In Settings, Devices: the first characters of the identifier macOS gives a device, which tells two devices of one kind apart. The placeholder is those characters, such as 2C554EC7.")) }
        // The apps the app has a name for; an identifier alone says nothing to the user.
        let applications = reported.applications.map { ($0, apps.name(for: $0)) }.filter { $0.0 != $0.1 }.prefix(2).map(\.1)
        let used = applications.isEmpty ? nil : s(.init("Most used: \(applications.formatted(.list(type: .and, width: .narrow)))", comment: "In Settings, Devices: the apps used most on a device. The placeholder is a list of app names."))
        // When it was used and for what first, which tell devices apart; the identifiers after.
        let use = LocalizedText.facts([days, used].compactMap { $0 })
        let facts = LocalizedText.facts([records, identifier, build].compactMap { $0 })
        var row = SettingsPage.Row(
            "devices.\(device.id)", kind, note: [use, facts].joined(separator: "\n"), keywords: [device.label ?? ""] + applications,
            control: .textField(value: device.label ?? "", placeholder: s(.init("Name", comment: "In Settings, Devices: what the field for the name the user gives a device shows while it has none."))) { try? await library.setLabel($0, forDevice: device.id) }
        )
        // The whole identifier that the system's sync gives the device.
        row.toolTip = device.syncIdentifier
        return row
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

    // MARK: - About

    private var about: SettingsPage {
        let s = strings, k = strings.words
        return SettingsPage(
            id: .about, title: s(.init("settings.about", defaultValue: "About", comment: "The name of the About pane of Settings, which shows the app’s version and opens its acknowledgments, in its sidebar and its window’s title.")),
            symbolName: "info.circle", section: .about,
            keywords: k(.init("version, build, copyright, acknowledgments, licenses, open source", comment: "Search words for the About pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(id: "about.header", content: .header { SettingsAboutView(strings: s) }),
                SettingsPage.Group(id: "about.links", content: .rows([
                    SettingsPage.Row(
                        "about.acknowledgments", s(Self.acknowledgmentsTitle),
                        keywords: k(.init("licenses, open source, credits, notices, models, packages", comment: "Search words for the acknowledgments in Settings: other words a user may type to find them. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .subpage(.acknowledgments)
                    ),
                ])),
            ]
        )
    }

    static let acknowledgmentsTitle = LocalizedStringResource("Acknowledgments", comment: "In Settings, About: the row that opens the acknowledgments of the open-source software and models in the app, and the title of that page.")
}
