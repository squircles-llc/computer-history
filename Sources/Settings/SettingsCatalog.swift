import AppKit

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
        pages = [general, audio, storage, search, devices, permissions, shortcuts]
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
                    let own = group.keywords.flatMap { keywords in
                        group.title.map { SettingsSearchIndex.Entry(destination: SettingsDestination(page.id, row: group.id), title: $0, keywords: keywords, page: page.title) }
                    }
                    return [own].compactMap { $0 } + group.content.declaredRows.compactMap { entry(for: $0, in: group, of: page) }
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
                case .apps(let list, _):
                    let chosen = list.chosen()
                    entries += chosen.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: list.rowPrefix + $0), title: list.icons.name(for: $0), keywords: [$0],
                            group: list.title ?? group.title, page: page.title
                        )
                    }
                    // An app that is not on the list is found too, and leads to the list, where it is added.
                    guard list.findsOtherApps else { break }
                    let known = Set(chosen.map { $0.lowercased() } + [Bundle.main.bundleIdentifier?.lowercased()].compactMap { $0 })
                    entries += await list.icons.applications().filter { !known.contains($0.bundleID.lowercased()) }.map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: group.id), title: $0.name, keywords: [$0.bundleID], group: list.title ?? group.title, page: page.title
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
        var local = SettingsPage.Row("general.local", s(.init("Recordings are stored locally and never leave this Mac.", comment: "In Settings, General: a note at the top of the pane.")))
        // It says something and sets nothing.
        local.isSearchable = false
        let excluded = SettingsPage.AppList(
            rowPrefix: "general.excludedApps.", chosen: { preferences.excludedBundleIDs },
            add: { preferences.excludedBundleIDs.formUnion($0) }, remove: { preferences.excludedBundleIDs.subtract($0) }, isEnabled: { true },
            empty: s(Self.noApps), prompt: s(.init("Select apps to exclude from recordings.", comment: "In Settings, General: the sentence at the top of the sheet that adds apps to the list of excluded apps.")),
            findsOtherApps: true, icons: apps, strings: strings
        )
        return SettingsPage(id: .general, title: s(.init("General", comment: "The name of the General pane of Settings, in its sidebar and its window’s title.")), symbolName: "gearshape", groups: [
            SettingsPage.Group(id: "general.local", content: .rows([local])),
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
                        "Agents on this Mac can search and read what \(LocalizedText.appName) recorded, except apps you excluded. They can’t change anything.",
                        comment: "In Settings, General: the note under the switch that lets AI agents on this Mac read the recordings. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    keywords: k(.init("MCP, Model Context Protocol, AI, assistant, server, tools", comment: "Search words for the switch that lets AI agents read the recordings in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.allowsAgents }) { isOn, _ in preferences.allowsAgents = isOn }
                ),
                command,
            ])),
        ], refreshes: [(.permissionsDidChange, monitor), (.privateBrowsersDidChange, services.privateWindows)], willAppear: { [services] in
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
                let allow = SettingsPage.Action(title: s(.init("Allow…", comment: "In Settings, Permissions: a button beside a permission that is not given, which asks for it or opens where it is given."))) { _ in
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
                    SettingsPage.State(value: s(.init("Allowed", comment: "In Settings, Permissions: beside a permission’s name, when the user has given it.")))
                case .refused?:
                    SettingsPage.State(
                        symbol: ("exclamationmark.triangle.fill", .systemOrange),
                        value: s(.init("Not Allowed", comment: "In Settings, Permissions: beside a permission’s name, when the user has not given it.")), actions: [allow]
                    )
                case .notDecided?:
                    SettingsPage.State(value: s(.init("Not Asked", comment: "In Settings, Permissions: beside a permission’s name, when macOS has not asked the user about it yet.")), actions: [allow])
                }
            })
            row.isSearchable = false
            return row
        }
    }

    /// What the note under the reminder says in a state of the Notifications permission;
    /// `nil` where it says nothing.
    static func reminderAdvice(in state: PermissionState, strings s: SettingsStrings = .app) -> String? {
        switch state {
        case .refused: s(.init("Notifications are turned off for \(LocalizedText.appName).", comment: "In Settings, General: the note under the pause reminder while the app’s notifications are turned off in System Settings. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."))
        case .limited: s(.init("Notifications from \(LocalizedText.appName) aren’t shown on the desktop.", comment: "In Settings, General: the note under the pause reminder while the app’s notifications are allowed but not shown on the desktop as they arrive. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."))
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
            ? open(place, strings: s)
            : s(.init("Open \(place) Settings…", comment: "In Settings, General: a button under the pause reminder that opens the app’s page in the Notifications settings. The placeholder is the name of that pane of System Settings, such as Notifications."))
    }


    /// The title of a button that opens a place in System Settings.
    private static func open(_ place: String, strings s: SettingsStrings) -> String {
        s(.init("Open \(place)…", comment: "A command that opens where a permission is given: an item of the app’s menu, or a button in Settings. The placeholder is the name of that place in System Settings."))
    }

    /// A row that says what excluding apps does to what its pane records, with a button that
    /// opens the list of excluded apps in General.
    private func excludedAppsRow(_ id: String, _ title: String, note: String? = nil) -> SettingsPage.Row {
        var row = SettingsPage.Row(
            id, title, note: note,
            control: .button(title: strings(.init("Excluded Apps…", comment: "In Settings, Audio: a button that opens the list of excluded apps in the General pane of Settings.")), isDestructive: false) { view in
                (view.window?.windowController as? SettingsWindowController)?.open(SettingsDestination(.general, row: Self.excludedAppsGroup))
            }
        )
        // Search finds the list itself.
        row.isSearchable = false
        return row
    }

    /// The group of General that lists the excluded apps.
    static let excludedAppsGroup = "general.excludedApps"

    // MARK: - Audio

    private var audio: SettingsPage {
        let preferences = services.preferences
        let monitor = services.permissions
        let s = strings, k = strings.words
        var local = SettingsPage.Row("audio.local", s(.init("What is said in audio recordings is transcribed on this Mac for search.", comment: "In Settings, Audio: a note at the top of the pane. Audio is turned on and off in the menu bar menu, not in Settings.")))
        // It says something and sets nothing: the pane is found by its words.
        local.isSearchable = false
        let excluded = excludedAppsRow(
            "audio.excludedApps", s(.init("Apps you exclude are left out of audio recordings.", comment: "In Settings, Audio: a line beside the button that opens the Excluded Apps pane.")),
            note: s(.init("While one of them uses the microphone, the microphone isn’t recorded.", comment: "In Settings, Audio: the note under the line that says excluded apps are left out of audio recordings."))
        )
        let apps = apps
        let suggestion = SettingsPage.Row(
            "audio.suggestion", s(.init("Suggest recording audio when an app uses the microphone", comment: "In Settings, Audio: a switch. While it is on, the app offers to record audio when another app starts to use the microphone.")),
            searchTitle: s(.init("Audio Recording Suggestions", comment: "In Settings, Audio: the short name of the switch that offers to record audio when an app uses the microphone, shown as a search result.")),
            note: s(.init("Not for the apps in the list below.", comment: "In Settings, Audio: the note under the switch that suggests recording audio; the list under it holds the apps for which it is not suggested.")),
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
            icons: apps, strings: strings,
            title: s(.init("Don’t Suggest Recording For", comment: "In Settings, Audio: the name of the list of apps for which the app no longer suggests recording audio, read by VoiceOver."))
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
                SettingsPage.Group(id: "audio.excludedApps", content: .rows([excluded])),
                // The switch and the apps it leaves out, in one plate under one title, as System
                // Settings shows a switch with its own list.
                SettingsPage.Group(
                    id: "audio.suggestion", title: s(.init("Recording Suggestions", comment: "In Settings, Audio: the title of the group with the switch that suggests recording audio when an app uses the microphone, and the list of apps it is not suggested for.")),
                    footer: s(.init("Follow the laws on recording other people where you and they are.", comment: "In Settings, Audio: a note under the switch that suggests recording audio.")),
                    content: .apps(notSuggested, above: [suggestion])
                ),
                SettingsPage.Group(
                    id: "audio.permissions", title: s(.init("Permissions", comment: "The name of the Permissions pane of Settings, in its sidebar and its window’s title.")),
                    content: .rows(permissions)
                ),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    /// A permission's row: its name in System Settings, what it is for, whether it is
    /// allowed, and, while it is not, the button that asks for it or opens where it is given.
    private func permissionRow(_ permission: Permission, id: String, keywords: [String]) -> SettingsPage.Row {
        let monitor = services.permissions
        let s = strings
        var row = SettingsPage.Row(
            id, permission.settingsPlace,
            note: LocalizedText.sentences([permission.purpose, permission.advice(in: monitor.state(of: permission))].compactMap { $0 }),
            keywords: keywords,
            control: .state {
                switch monitor.state(of: permission) {
                case .allowed:
                    return SettingsPage.State(value: s(.init("Allowed", comment: "In Settings, Permissions: beside a permission’s name, when the user has given it.")))
                case .limited:
                    // Allowed, but not shown as they arrive: the button opens the app's page in
                    // Notifications, where they are shown on the desktop.
                    return SettingsPage.State(
                        value: s(.init("Allowed", comment: "In Settings, Permissions: beside a permission’s name, when the user has given it.")),
                        actions: [SettingsPage.Action(title: s(.init("notifications.options", defaultValue: "Options…", comment: "In Settings, Permissions: a button beside Notifications while they are allowed but not shown on the desktop; it opens the app’s page in the Notifications settings, as the Options menu of a notification does."))) { _ in monitor.allow(permission) }]
                    )
                case .refused:
                    return SettingsPage.State(
                        symbol: ("exclamationmark.triangle.fill", .systemOrange),
                        value: s(.init("Not Allowed", comment: "In Settings, Permissions: beside a permission’s name, when the user has not given it.")),
                        actions: [Self.allow(permission, monitor: monitor, strings: s)]
                    )
                case .notDecided:
                    return SettingsPage.State(
                        value: s(.init("Not Asked", comment: "In Settings, Permissions: beside a permission’s name, when macOS has not asked the user about it yet.")),
                        actions: [Self.allow(permission, monitor: monitor, strings: s)]
                    )
                }
            }
        )
        // Notifications that are not shown on the desktop are said only while they are not.
        row.noteVaries = true
        return row
    }

    /// Allowing shows the system's request where it still shows one, else the list in
    /// System Settings.
    private static func allow(_ permission: Permission, monitor: PermissionMonitor, strings s: SettingsStrings) -> SettingsPage.Action {
        SettingsPage.Action(title: s(.init("Allow…", comment: "In Settings, Permissions: a button beside a permission that is not given, which asks for it or opens where it is given."))) { view in
            // The system has no request for Full Disk Access: the user adds the app to a list,
            // so the steps are said before the list opens.
            guard permission == .fullDiskAccess, let window = view.window else { return monitor.allow(permission) }
            let alert = NSAlert()
            alert.messageText = s(.init("Allow Full Disk Access in System Settings", comment: "The title of the alert shown before System Settings opens where Full Disk Access is given."))
            alert.informativeText = Permission.fullDiskAccessSteps
            alert.addButton(withTitle: s(.init("Open System Settings", comment: "The button of an alert that opens System Settings where a permission is given.")))
            alert.addButton(withTitle: s(.cancel))
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { monitor.allow(permission) }
            }
        }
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
                                    "\(size) (since \($0.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, capitalizationContext: .middleOfSentence))))",
                                    comment: "In Settings, Storage: how much disk space the recordings use, and since when. The first placeholder is the size, such as 12.4 GB; the second is the date of the earliest recording."
                                ))
                            } ?? size
                        }
                    ),
                    SettingsPage.Row(
                        "storage.retention", s(.init("Retention Period", comment: "In Settings, Storage: the label of a pop-up menu that chooses how long recordings are kept before they are deleted.")),
                        note: s(.init(
                            "Keeping recordings for less time saves space, but search can’t go back as far.",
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
                        control: .button(title: s(Self.deleteTitle), isDestructive: true) { view in Self.deleteAllData(services: services, strings: s, from: view) }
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
        let services = services, readiness = readiness
        let s = strings, k = strings.words
        let models: [(id: String, title: String, store: ModelStore, wording: ModelStatusView.Wording, keywords: [String])] = [
            (
                "search.searchModel", s(.init("Search Model", comment: "The name of the search model, which finds text by meaning: a button of the search panel that offers it, and its row in Settings.")), services.searchModel, .search,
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
        // How far the recordings are prepared: the whole first, then each kind of work, every
        // kind always there so that no row comes or goes as the work does.
        var status = SettingsPage.Row(
            "search.status", s(.init("Status", comment: "In Settings, Search: the name, in search results, of the row that shows how far the recordings are prepared for search. The row itself shows its state in place of this name.")),
            note: readiness.readiness.note,
            keywords: k(.init("indexing, progress, preparing, ready", comment: "Search words for the search status in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .progress { (readiness.readiness.value, readiness.readiness.fraction) }
        )
        status.noteVaries = true
        let kinds: [(SearchReadiness.Kind, String)] = [
            (.text, s(.init("Text on Screen", comment: "In Settings, Search: a kind of work that prepares recordings for search: reading the text in pictures of the screen. Beside it is how much is left."))),
            (.speech, s(.init("Speech", comment: "In Settings, Search: a kind of work that prepares recordings for search: writing down what was said in recorded audio. Beside it is how much is left."))),
            (.words, s(.init("Search Index", comment: "In Settings, Search: a kind of work that prepares recordings for search: the index of the words of all recorded text. Beside it is how much is left."))),
            (.meaning, s(.init("Similar Wording", comment: "In Settings, Search: a kind of work that prepares recordings for search: preparing text so that search finds text with a similar meaning. Beside it is how much is left."))),
            (.pictures, s(.init("Picture Contents", comment: "In Settings, Search: a kind of work that prepares recordings for search: looking at pictures of the screen for what they show. Beside it is how much is left."))),
        ]
        let work = kinds.map { kind, title in
            var row = SettingsPage.Row("search.status.\(kind.rawValue)", title, control: .state { SettingsPage.State(value: readiness.readiness.value(of: kind)) })
            // Search finds the status as one row.
            row.isSearchable = false
            return row
        }
        return SettingsPage(id: .search, title: s(.init("settings.search", defaultValue: "Search", comment: "The name of the Search pane of Settings, which holds the models search uses and how far the recordings are prepared, in its sidebar and its window’s title.")),
            symbolName: "magnifyingglass", keywords: k(.init("models, indexing, find", comment: "Search words for the Search pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")), groups: [
                SettingsPage.Group(id: "search.models", title: s(.init("Models", comment: "In Settings, Search: the title of the group of the models that search can download.")), content: .rows(models.map { Self.modelRow($0.id, $0.title, store: $0.store, wording: $0.wording, keywords: $0.keywords, strings: s) })),
                SettingsPage.Group(id: "search.status", title: s(.init("Indexing", comment: "In Settings, Search: the title of the group that says how far the recordings are prepared for search: the overall status, then each kind of work.")), content: .rows([status] + work)),
            ],
            refreshes: models.map { (.modelStateDidChange, $0.store) } + [(.searchReadinessDidChange, readiness)],
            willAppear: { readiness.start() }, didDisappear: { readiness.stop() }
        )
    }

    /// The button that asks whether to delete what its row names.
    private static let deleteTitle = LocalizedStringResource("Delete…", comment: "In Settings: a button that asks whether to delete what its row names, then deletes it.")

    /// A model's row: what search does with it or lacks without it, its size, how far its
    /// download has come, and the button for what can be done with it now.
    static func modelRow(
        _ id: String, _ title: String, store: ModelStore, wording: ModelStatusView.Wording, keywords: [String] = [], strings s: SettingsStrings = .app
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
                    SettingsPage.State(value: s(.init("model.preparing", defaultValue: "Preparing…", comment: "In Settings, Search: beside a model while the downloaded model is made ready.")), progress: .spinning)
                case .installed:
                    SettingsPage.State(value: installed, actions: [SettingsPage.Action(title: s(deleteTitle), isDestructive: true) { view in
                        delete(store, wording: wording, strings: s, from: view)
                    }])
                }
            }
        )
        return row
    }

    private static func delete(_ store: ModelStore, wording: ModelStatusView.Wording, strings s: SettingsStrings, from view: NSView) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = wording.deleteQuestion
        alert.informativeText = s(.init("You can download it again later.", comment: "In Settings, Search: the text of the alert shown before a downloaded model is deleted."))
        alert.addButton(withTitle: wording.deleteTitle)
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { store.delete() }
        }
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
        let facts = LocalizedText.facts([identifier, build, days, records].compactMap { $0 })
        // The apps the app has a name for; an identifier alone says nothing to the user.
        let applications = reported.applications.map { ($0, apps.name(for: $0)) }.filter { $0.0 != $0.1 }.prefix(2).map(\.1)
        let used = applications.isEmpty ? nil : s(.init("Most used: \(applications.formatted(.list(type: .and, width: .narrow)))", comment: "In Settings, Devices: the apps used most on a device. The placeholder is a list of app names."))
        var row = SettingsPage.Row(
            "devices.\(device.id)", kind, note: [facts, used].compactMap { $0 }.joined(separator: "\n"), keywords: [device.label ?? ""] + applications,
            control: .textField(value: device.label ?? "", placeholder: s(.init("Name", comment: "In Settings, Devices: what the field for the name the user gives a device shows while it has none."))) { try? await library.setLabel($0, forDevice: device.id) }
        )
        // The whole identifier that the system's sync gives the device.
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
        // Where a permission that is given is taken away: one button for the pane.
        var settings = SettingsPage.Row(
            "permissions.settings", s(.init("Permissions are turned on and off in \(SystemSettingsNames.systemSettings).", comment: "In Settings, Permissions: a line beside the button that opens Privacy & Security in System Settings. The placeholder is the name of System Settings.")),
            control: .button(title: Self.open(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings, strings: s), isDestructive: false) { _ in monitor.openPrivacySettings() }
        )
        settings.isSearchable = false
        return SettingsPage(
            id: .permissions, title: s(.init("Permissions", comment: "The name of the Permissions pane of Settings, in its sidebar and its window’s title.")), symbolName: "hand.raised",
            keywords: k(.init("privacy, security, access, allow", comment: "Search words for the Permissions pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                SettingsPage.Group(
                    id: "permissions.list",
                    description: s(.init(
                        "\(LocalizedText.appName) keeps working without a permission and records what it can.",
                        comment: "In Settings, Permissions: the description over the list of permissions. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."
                    )),
                    content: .rows(rows)
                ),
                SettingsPage.Group(id: "permissions.settings", content: .rows([settings])),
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
                    keywords: k(.init("trackpad, mouse, gesture, wheel", comment: "Search words for the switch Open with Scroll in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.opensWithScrollGesture }) { isOn, _ in preferences.opensWithScrollGesture = isOn }
                ),
            ])),
        ])
    }
}
