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
    private let applications: Applications

    init(services: AppServices, strings: SettingsStrings = .app, apps: AppCatalog = .shared) {
        self.services = services
        self.strings = strings
        self.apps = apps
        applications = Applications(apps: apps, preferences: services.preferences)
        pages = [general, screen, storage, search, devices, permissions, shortcuts]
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

    /// Reads the apps again the next time they are asked for: an app may have been installed
    /// since the window was last shown.
    func forgetApplications() { applications.forget() }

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
                case .applications(let list):
                    entries += await list.load().map {
                        SettingsSearchIndex.Entry(
                            destination: SettingsDestination(page.id, row: SettingsPage.applicationRowID($0.bundleID)), title: $0.name,
                            keywords: [$0.bundleID], group: group.title, page: page.title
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
            note: [row.searchTitle == nil || row.isCode ? nil : row.title, row.note(), group.footer].compactMap { $0 }.joined(separator: "\n")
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
            "general.reminder", s("Remind me after recording has been paused for an hour"), searchTitle: s("Pause Reminder"),
            note: Self.reminderAdvice(in: monitor.state(of: .notifications), strings: s),
            keywords: k("notification, pause, resume, alert, reminder"),
            control: .toggle(isOn: { preferences.remindsWhenPaused }) { isOn, _ in preferences.remindsWhenPaused = isOn }
        )
        reminder.noteVaries = true
        reminder.noteButton = ({ Self.reminderButtonTitle(strings: s) }, { monitor.allow(.notifications) })
        reminder.isEnabled = { monitor.state(of: .notifications) != .refused }
        var command = SettingsPage.Row(
            "general.agentCommand", AgentServer.command(), searchTitle: s("MCP Server Command"),
            note: s("To connect an agent, add this command to it as an MCP server."),
            keywords: k("MCP, Model Context Protocol, server, connect, copy, command"),
            control: .button(title: s("Copy"), isDestructive: false) { _ in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(AgentServer.command(), forType: .string)
            }
        )
        command.isCode = true
        let apps = apps
        let suggestion = SettingsPage.Row(
            "general.audioSuggestion", s("Suggest recording audio when an app uses the microphone"), searchTitle: s("Audio Recording Suggestions"),
            keywords: k("microphone, call, meeting, offer, suggest, sound, record audio"),
            control: .toggle(isOn: { preferences.suggestsAudioRecording }) { isOn, _ in preferences.suggestsAudioRecording = isOn }
        )
        // The apps the user answered "Don’t Suggest" for, by name, each with a button that
        // takes it out of the list, and under them one that empties the list. While the
        // suggestion is off the buttons are dimmed and the list keeps its apps.
        let notSuggested: () async -> [SettingsPage.Row] = {
            let bundleIDs = preferences.audioNotSuggestedBundleIDs.sorted { apps.name(for: $0).localizedStandardCompare(apps.name(for: $1)) == .orderedAscending }
            guard !bundleIDs.isEmpty else { return [] }
            var rows = bundleIDs.map { bundleID in
                var row = SettingsPage.Row(
                    "general.audioNotSuggested.\(bundleID)", apps.name(for: bundleID), keywords: [bundleID],
                    control: .button(title: s("Remove"), isDestructive: false) { _ in preferences.audioNotSuggestedBundleIDs.remove(bundleID) }
                )
                row.icon = { apps.icon(for: bundleID) }
                row.isEnabled = { preferences.suggestsAudioRecording }
                return row
            }
            var removeAll = SettingsPage.Row(
                "general.audioNotSuggested.removeAll", "",
                control: .button(title: s("Remove All"), isDestructive: false) { _ in preferences.audioNotSuggestedBundleIDs = [] }
            )
            removeAll.isSearchable = false
            removeAll.isEnabled = { preferences.suggestsAudioRecording }
            rows.append(removeAll)
            return rows
        }
        return SettingsPage(id: .general, title: s("General"), symbolName: "gearshape", groups: [
            SettingsPage.Group(id: "general.application", content: .rows([
                SettingsPage.Row(
                    "general.login", s("Open at Login"), keywords: k("startup, start, launch, boot, login items, autostart"),
                    control: .toggle(isOn: system.opensAtLogin) { isOn, view in
                        do { try system.setOpensAtLogin(isOn) } catch { view.presentError(error) }
                    }
                ),
                SettingsPage.Row(
                    "general.dock", s("Show in Dock"), keywords: k("icon, app switcher, menu bar"),
                    control: .toggle(isOn: { preferences.showsInDock }) { isOn, _ in preferences.showsInDock = isOn }
                ),
            ])),
            SettingsPage.Group(id: "general.reminder", content: .rows([reminder])),
            SettingsPage.Group(
                id: "general.audio", title: s("Audio"),
                footer: s("Make sure you follow the laws on recording other people that apply where you and they are."), content: .rows([suggestion])
            ),
            SettingsPage.Group(id: "general.audioNotSuggested", title: s("Don’t Suggest For"), content: .loaded(notSuggested, empty: s("No Apps"))),
            SettingsPage.Group(id: "general.agents", title: s("Agents"), content: .rows([
                SettingsPage.Row(
                    "general.agents", AgentServer.allowTitle, searchTitle: s("External Agents"),
                    note: s("Agents on this Mac can search and read what Computer History recorded, except apps you excluded. They can’t change anything."),
                    keywords: k("MCP, Model Context Protocol, AI, assistant, server, tools"),
                    control: .toggle(isOn: { preferences.allowsAgents }) { isOn, _ in preferences.allowsAgents = isOn }
                ),
                command,
            ])),
        ], refreshes: [(.permissionsDidChange, monitor), (.preferencesDidChange, preferences)], willAppear: { monitor.check() })
    }

    /// What the note under the reminder says in a state of the Notifications permission;
    /// `nil` where it says nothing.
    static func reminderAdvice(in state: PermissionState, strings s: SettingsStrings = .app) -> String? {
        switch state {
        case .refused: s("Notifications are turned off for Computer History.")
        case .limited: Permission.notifications.advice(in: .limited)
        case .allowed, .notDecided: nil
        }
    }

    /// The button that opens the app's page in Notifications.
    static func reminderButtonTitle(strings s: SettingsStrings = .app) -> String {
        let place = Permission.notifications.settingsPlace
        return place == SystemSettingsNames.systemSettings ? s("Open \(place)…") : s("Open \(place) Settings…")
    }


    // MARK: - Screen

    private var screen: SettingsPage {
        let preferences = services.preferences
        let list = SettingsPage.ApplicationList(
            load: { [applications] in await applications.value },
            isExcluded: { preferences.excludedBundleIDs.contains($0) },
            setExcluded: { bundleID, isExcluded in
                var excluded = preferences.excludedBundleIDs
                if isExcluded { excluded.insert(bundleID) } else { excluded.remove(bundleID) }
                preferences.excludedBundleIDs = excluded
            },
            icons: apps, strings: strings
        )
        let s = strings, k = strings.words
        var local = SettingsPage.Row("screen.local", s("Screen recordings are stored locally and never leave this Mac."))
        // It says something and sets nothing: the pane is found by its words.
        local.isSearchable = false
        return SettingsPage(
            id: .screen, title: s("Screen"), symbolName: "display", keywords: k("display, recording, capture, privacy, local, cloud, upload"),
            groups: [
                SettingsPage.Group(id: "screen.local", content: .rows([local])),
                SettingsPage.Group(
                    id: "screen.exclude", title: s("Exclude Apps"),
                    footer: s("Turn on the apps you do not want recorded. Their windows are left out of every frame."), content: .applications(list)
                ),
            ]
        )
    }

    /// The apps in the folders that hold apps and the excluded apps that are no longer there,
    /// by name; this app is left out. Read away from the main thread, once until forgotten.
    private final class Applications {
        private let apps: AppCatalog
        private let preferences: Preferences
        private var reading: Task<[SettingsPage.Application], Never>?

        init(apps: AppCatalog, preferences: Preferences) {
            self.apps = apps
            self.preferences = preferences
        }

        func forget() { reading = nil }

        var value: [SettingsPage.Application] {
            get async {
                if reading == nil {
                    let apps = apps
                    let excluded = preferences.excludedBundleIDs
                    let own = Bundle.main.bundleIdentifier
                    reading = Task {
                        var names: [String: String] = [:]
                        for application in await apps.folderApplications() { names[application.bundleID] = application.name }
                        for bundleID in excluded where names[bundleID] == nil { names[bundleID] = apps.name(for: bundleID) }
                        if let own { names[own] = nil }
                        return names.map { SettingsPage.Application(bundleID: $0.key, name: $0.value) }
                            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    }
                }
                return await reading?.value ?? []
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
            id: .storage, title: s("Storage"), symbolName: "externaldrive", keywords: k("disk, space, library, data"),
            groups: [
                SettingsPage.Group(id: "storage.space", content: .rows([
                    SettingsPage.Row(
                        "storage.used", s("Disk Space Used"), keywords: k("storage, size, usage, library, GB"),
                        control: .value {
                            guard let statistics = try? await services.library.statistics() else { return "" }
                            let size = ByteCountFormatter.string(fromByteCount: statistics.byteCount, countStyle: .file)
                            return statistics.earliestDate.map { s("\(size) (since \($0.formatted(date: .abbreviated, time: .omitted)))") } ?? size
                        }
                    ),
                    SettingsPage.Row(
                        "storage.retention", s("Retention Period"),
                        note: s("If you reduce the retention period, you will save more space. This will also limit how far back you can search."),
                        keywords: k("keep, delete old, history, duration, how long, age, expire"),
                        control: .popUp(options: periods.map(\.title), selection: { periods.firstIndex(of: preferences.retentionPeriod) ?? 0 }) { index, view, revert in
                            Self.setRetention(periods[index], preferences: preferences, strings: s, from: view, revert: revert)
                        }
                    ),
                ])),
                SettingsPage.Group(id: "storage.delete", content: .rows([
                    SettingsPage.Row(
                        "storage.deleteAll", s("Delete All Data"), keywords: k("erase, reset, remove, clear, wipe, trash, recordings"),
                        control: .button(title: s("Delete…"), isDestructive: true) { view in Self.deleteAllData(services: services, strings: s, from: view) }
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
        alert.messageText = s("This will delete all data older than \(period.title). Are you sure you want to proceed?")
        alert.addButton(withTitle: s("Delete"))
        alert.addButton(withTitle: s("Cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { preferences.retentionPeriod = period } else { revert() }
        }
    }

    private static func deleteAllData(services: AppServices, strings s: SettingsStrings, from view: NSView) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = s("Are you sure you want to permanently delete all Computer History recordings?")
        alert.informativeText = s("This cannot be undone.")
        alert.addButton(withTitle: s("Delete All Data"))
        alert.addButton(withTitle: s("Cancel"))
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
        return SettingsPage(id: .search, title: s("Search"), symbolName: "magnifyingglass", keywords: k("models, indexing, find"), groups: [
            SettingsPage.Group(id: "search.models", content: .rows([
                model("search.searchModel", s("Search Model"), services.searchModel, .search, keywords: k("model, download, meaning, semantic, similar, AI")),
                model("search.pictureModel", s("Picture Model"), services.pictureModel, .pictures, keywords: k("model, download, image, photo, visual, AI")),
                model("search.rankingModel", s("Ranking Model"), services.rerankerModel, .ranking, keywords: k("model, download, order, relevance, best, AI")),
                model(
                    "search.transcriptionModel", s("Transcription Model"), services.transcriptionModel, .transcription,
                    keywords: k("model, download, speech, audio, voice, transcript, said, AI")
                ),
            ])),
            SettingsPage.Group(id: "search.status", content: .rows([
                SettingsPage.Row("search.status", s("Status"), keywords: k("indexing, progress, preparing, ready"), control: .view {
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
            id: .devices, title: s("Devices"), symbolName: "laptopcomputer.and.iphone", keywords: k("iPhone, iPad, Mac, Apple Watch, name, rename"),
            groups: [
                SettingsPage.Group(
                    id: "devices.list",
                    footer: s("macOS reports the activity of the devices signed in to your Apple Account, but not their names. Give each a name to tell them apart in a moment’s info."),
                    content: .loaded({
                        let reported = (try? await library.reportedDevices()) ?? []
                        // This Mac is the one with a hardware identifier; it is named by the system.
                        return reported.filter { $0.device.identifier == nil }.sorted { $0.interval.end > $1.interval.end }.map { Self.row(for: $0, library: library, strings: s, apps: apps) }
                    }, empty: s("No other device’s activity has been reported. It is read with \(Permission.fullDiskAccess.settingsPlace) once you allow it."))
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
        let format = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let start = reported.interval.start.formatted(format), end = reported.interval.end.formatted(format)
        let days = start == end ? start : s("\(start) – \(end)")
        let records = s("\(reported.recordCount) records")
        let facts = device.systemBuild.map { s("Build \($0) · \(days) · \(records)") } ?? s("\(days) · \(records)")
        let applications = reported.applications.prefix(2).map(apps.name(for:))
        let used = applications.isEmpty ? s("Most used: none reported") : s("Most used: \(applications.formatted(.list(type: .and, width: .narrow)))")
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
            .screenRecording: k("privacy, security, access, allow, permission, capture, screenshot, screen"),
            .accessibility: k("privacy, security, access, allow, permission, keyboard, typing, clicks, accessibility"),
            .microphone: k("privacy, security, access, allow, permission, mic, audio, sound, voice"),
            .systemAudio: k("privacy, security, access, allow, permission, sound, audio, speaker"),
            .fullDiskAccess: k("privacy, security, access, allow, permission, files, folders, devices"),
            .contacts: k("privacy, security, access, allow, permission, people, names, address book"),
            .notifications: k("privacy, security, access, allow, permission, alerts, banner, reminder"),
        ]
        let rows = Permission.allCases.map { permission in
            SettingsPage.Row(
                "permissions.\(permission.rawValue)", permission.settingsPlace,
                note: [permission.purpose, permission.advice(in: monitor.state(of: permission))].compactMap { $0 }.joined(separator: " "),
                keywords: keywords[permission] ?? [],
                control: .status({
                    let isGranted = !monitor.missing.contains(permission)
                    // Allowing shows the system's request where it still shows one, else the
                    // list in System Settings; what is allowed is taken away there.
                    return SettingsPage.Status(
                        isGood: isGranted, text: isGranted ? s("Allowed") : s("Not Allowed"),
                        buttonTitle: isGranted ? s("Open \(SystemSettingsNames.systemSettings)") : s("Allow…")
                    )
                }, action: { monitor.allow(permission) })
            )
        }
        var unreadable = SettingsPage.Row(
            "permissions.nowPlaying", s("Now Playing can’t be read on this version of macOS."), searchTitle: s("Now Playing"), keywords: k("music, media")
        )
        unreadable.symbol = ("exclamationmark.triangle.fill", .systemOrange)
        return SettingsPage(
            id: .permissions, title: s("Permissions"), symbolName: "hand.raised", keywords: k("privacy, security, access, allow"),
            groups: [
                SettingsPage.Group(
                    id: "permissions.list",
                    footer: s("Computer History keeps working without a permission and records what it can. Each permission is given in \(SystemSettingsNames.systemSettings)."),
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
        return SettingsPage(id: .shortcuts, title: s("Shortcuts"), symbolName: "keyboard", keywords: k("keyboard, hotkey, key"), groups: [
            SettingsPage.Group(id: "shortcuts.keys", content: .rows([
                SettingsPage.Row(
                    "shortcuts.search", s("Search Computer History"), keywords: k("hotkey, keyboard, open, timeline, overlay"),
                    control: .shortcut(get: { preferences.timelineShortcut }, set: { preferences.timelineShortcut = $0 }, default: .defaultTimeline)
                ),
                SettingsPage.Row(
                    "shortcuts.marker", s("Add Marker"), keywords: k("hotkey, keyboard, bookmark, flag, mark"),
                    control: .shortcut(get: { preferences.markerShortcut }, set: { preferences.markerShortcut = $0 }, default: .defaultMarker)
                ),
            ])),
            SettingsPage.Group(id: "shortcuts.scroll", content: .rows([
                SettingsPage.Row(
                    "shortcuts.scroll", s("Use Control + Option + Scroll to open Computer History"), searchTitle: s("Open with Scroll"),
                    keywords: k("trackpad, mouse, gesture, wheel"),
                    control: .toggle(isOn: { preferences.opensWithScrollGesture }) { isOn, _ in preferences.opensWithScrollGesture = isOn }
                ),
            ])),
        ])
    }
}
