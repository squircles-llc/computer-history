import AppKit

/// What Settings holds: the seven panes, each as groups of rows, declared once. The window
/// shows them, search finds them, and a link from elsewhere in the app names a row by its
/// identifier here.
final class SettingsCatalog {
    /// The width of a pane's rows inside their group, for a view of the app's own in a row.
    static let rowContentWidth = SettingsWindowController.detailWidth - 2 * SettingsPageViewController.margin - 2 * SettingsRowView.inset

    private let services: AppServices
    private(set) var pages: [SettingsPage] = []
    private let applications: Applications

    init(services: AppServices) {
        self.services = services
        applications = Applications(read: services.settingsSystem.applications, preferences: services.preferences)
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
                    return rows.map { Self.entry(for: $0, in: group, of: page) }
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
                    entries += await read().map { Self.entry(for: $0, in: group, of: page) }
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

    private static func entry(for row: SettingsPage.Row, in group: SettingsPage.Group, of page: SettingsPage) -> SettingsSearchIndex.Entry {
        SettingsSearchIndex.Entry(
            destination: SettingsDestination(page.id, row: row.id), title: row.title, keywords: row.keywords, group: group.title, page: page.title,
            note: [row.note(), group.footer].compactMap { $0 }.joined(separator: " ")
        )
    }

    // MARK: - General

    private var general: SettingsPage {
        let preferences = services.preferences
        let system = services.settingsSystem
        var command = SettingsPage.Row(
            "general.agentCommand", AgentServer.command(), note: "To connect an agent, add this command to it as an MCP server.",
            keywords: ["MCP", "Model Context Protocol", "server", "connect", "copy", "command"],
            control: .button(title: "Copy", isDestructive: false) { _ in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(AgentServer.command(), forType: .string)
            }
        )
        command.isCode = true
        return SettingsPage(id: .general, title: "General", symbolName: "gearshape", groups: [
            SettingsPage.Group(id: "general.application", content: .rows([
                SettingsPage.Row(
                    "general.login", "Open at Login", keywords: ["startup", "start", "launch", "boot", "login items", "autostart"],
                    control: .toggle(isOn: system.opensAtLogin) { isOn, view in
                        do { try system.setOpensAtLogin(isOn) } catch { view.presentError(error) }
                    }
                ),
                SettingsPage.Row(
                    "general.dock", "Show in Dock", keywords: ["icon", "app switcher", "menu bar"],
                    control: .toggle(isOn: { preferences.showsInDock }) { isOn, _ in preferences.showsInDock = isOn }
                ),
            ])),
            SettingsPage.Group(id: "general.reminder", content: .rows([
                SettingsPage.Row(
                    "general.reminder", "Remind me after recording has been paused for an hour",
                    keywords: ["notification", "pause", "resume", "alert", "reminder"],
                    control: .toggle(isOn: { preferences.remindsWhenPaused }) { isOn, _ in preferences.remindsWhenPaused = isOn }
                ),
            ])),
            SettingsPage.Group(id: "general.agents", title: "Agents", content: .rows([
                SettingsPage.Row(
                    "general.agents", AgentServer.allowTitle,
                    note: "Agents on this Mac can search and read what Computer History recorded, except apps you excluded. They can’t change anything.",
                    keywords: ["MCP", "Model Context Protocol", "AI", "assistant", "server", "tools"],
                    control: .toggle(isOn: { preferences.allowsAgents }) { isOn, _ in preferences.allowsAgents = isOn }
                ),
                command,
            ])),
        ])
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
            }
        )
        return SettingsPage(id: .screen, title: "Screen", symbolName: "display", keywords: ["display", "recording", "capture"], groups: [
            SettingsPage.Group(id: "screen.local", content: .rows([
                SettingsPage.Row(
                    "screen.local", "Screen recordings are stored locally and never leave this Mac.", keywords: ["privacy", "local", "cloud", "upload"]
                ),
            ])),
            SettingsPage.Group(
                id: "screen.exclude", title: "Exclude Apps",
                footer: "Turn on the apps you do not want recorded. Their windows are left out of every frame.", content: .applications(list)
            ),
        ])
    }

    /// The apps in the folders that hold apps and the excluded apps that are no longer there,
    /// by name; this app is left out. Read away from the main thread, once until forgotten.
    private final class Applications {
        private let read: @Sendable () -> [SettingsPage.Application]
        private let preferences: Preferences
        private var reading: Task<[SettingsPage.Application], Never>?

        init(read: @escaping @Sendable () -> [SettingsPage.Application], preferences: Preferences) {
            self.read = read
            self.preferences = preferences
        }

        func forget() { reading = nil }

        var value: [SettingsPage.Application] {
            get async {
                if reading == nil {
                    let read = read
                    let excluded = preferences.excludedBundleIDs
                    let own = Bundle.main.bundleIdentifier
                    reading = Task {
                        var names: [String: String] = [:]
                        for application in await Task.detached(operation: read).value { names[application.bundleID] = application.name }
                        for bundleID in excluded where names[bundleID] == nil { names[bundleID] = AppCatalog.shared.name(for: bundleID) }
                        if let own { names[own] = nil }
                        return names.map { SettingsPage.Application(bundleID: $0.key, name: $0.value) }
                            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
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
        return SettingsPage(
            id: .storage, title: "Storage", symbolName: "externaldrive", keywords: ["disk", "space", "library", "data"],
            groups: [
                SettingsPage.Group(id: "storage.space", content: .rows([
                    SettingsPage.Row(
                        "storage.used", "Disk Space Used", keywords: ["storage", "size", "usage", "library", "GB"],
                        control: .value {
                            guard let statistics = try? await services.library.statistics() else { return "" }
                            let size = ByteCountFormatter.string(fromByteCount: statistics.byteCount, countStyle: .file)
                            return statistics.earliestDate.map { "\(size) (since \($0.formatted(date: .abbreviated, time: .omitted)))" } ?? size
                        }
                    ),
                    SettingsPage.Row(
                        "storage.retention", "Retention Period",
                        note: "If you reduce the retention period, you will save more space. This will also limit how far back you can search.",
                        keywords: ["keep", "delete old", "history", "duration", "how long", "age", "expire"],
                        control: .popUp(options: periods.map(\.title), selection: { periods.firstIndex(of: preferences.retentionPeriod) ?? 0 }) { index, view, revert in
                            Self.setRetention(periods[index], preferences: preferences, from: view, revert: revert)
                        }
                    ),
                ])),
                SettingsPage.Group(id: "storage.delete", content: .rows([
                    SettingsPage.Row(
                        "storage.deleteAll", "Delete All Data", keywords: ["erase", "reset", "remove", "clear", "wipe", "trash", "recordings"],
                        control: .button(title: "Delete…", isDestructive: true) { view in Self.deleteAllData(services: services, from: view) }
                    ),
                ])),
            ],
            // Old recordings are deleted a moment after the retention period changes; all, when the user asks.
            refreshes: [(.libraryDidDeleteRecordings, nil)]
        )
    }

    private static func setRetention(_ period: RetentionPeriod, preferences: Preferences, from view: NSView, revert: @escaping () -> Void) {
        guard period != preferences.retentionPeriod else { return }
        guard period.cutoff() != nil, let window = view.window else {
            preferences.retentionPeriod = period
            return
        }
        let alert = NSAlert()
        alert.messageText = "This will delete all data older than \(period.title). Are you sure you want to proceed?"
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { preferences.retentionPeriod = period } else { revert() }
        }
    }

    private static func deleteAllData(services: AppServices, from view: NSView) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Are you sure you want to permanently delete all Computer History recordings?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Delete All Data")
        alert.addButton(withTitle: "Cancel")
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
        func model(_ id: String, _ title: String, _ store: ModelStore, _ wording: ModelStatusView.Wording, keywords: [String]) -> SettingsPage.Row {
            SettingsPage.Row(id, title, keywords: ["model", "download"] + keywords, control: .view {
                ModelStatusView(store: store, wording: wording, width: Self.rowContentWidth, offersDeletion: true)
            })
        }
        return SettingsPage(id: .search, title: "Search", symbolName: "magnifyingglass", keywords: ["models", "indexing", "find"], groups: [
            SettingsPage.Group(id: "search.models", content: .rows([
                model("search.searchModel", "Search Model", services.searchModel, .search, keywords: ["meaning", "semantic", "similar", "AI"]),
                model("search.pictureModel", "Picture Model", services.pictureModel, .pictures, keywords: ["image", "photo", "visual", "AI"]),
                model("search.rankingModel", "Ranking Model", services.rerankerModel, .ranking, keywords: ["order", "relevance", "best", "AI"]),
                model(
                    "search.transcriptionModel", "Transcription Model", services.transcriptionModel, .transcription,
                    keywords: ["speech", "audio", "voice", "transcript", "said", "AI"]
                ),
            ])),
            SettingsPage.Group(id: "search.status", content: .rows([
                SettingsPage.Row("search.status", "Status", keywords: ["indexing", "progress", "preparing", "ready"], control: .view {
                    let readiness = SearchReadinessView(width: Self.rowContentWidth)
                    readiness.read = { try? await services.indexingProgress() }
                    return readiness
                }),
            ])),
        ])
    }

    // MARK: - Devices

    private var devices: SettingsPage {
        let library = services.library
        return SettingsPage(
            id: .devices, title: "Devices", symbolName: "laptopcomputer.and.iphone", keywords: ["iPhone", "iPad", "Mac", "Apple Watch", "name", "rename"],
            groups: [
                SettingsPage.Group(
                    id: "devices.list",
                    footer: "macOS reports the activity of the devices signed in to your Apple Account, but not their names. Give each a name to tell them apart in a moment’s info.",
                    content: .loaded({
                        let reported = (try? await library.reportedDevices()) ?? []
                        // This Mac is the one with a hardware identifier; it is named by the system.
                        return reported.filter { $0.device.identifier == nil }.sorted { $0.interval.end > $1.interval.end }.map { Self.row(for: $0, library: library) }
                    }, empty: "No other device’s activity has been reported. It is read with \(Permission.fullDiskAccess.settingsPlace) once you allow it.")
                ),
            ],
            // A device's most used apps are named once their names are known.
            refreshes: [(AppCatalog.didChangeNotification, AppCatalog.shared)]
        )
    }

    /// A device's row: what macOS says it is, its system's build, the days and number of
    /// records reported and the apps most used on it, with a field for the name the user gives it.
    private static func row(for reported: ReportedDevice, library: Library) -> SettingsPage.Row {
        let device = reported.device
        let kind = MomentDescription.platformName(device.platform)
        let format = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let start = reported.interval.start.formatted(format), end = reported.interval.end.formatted(format)
        let records = reported.recordCount == 1 ? "1 record" : "\(reported.recordCount.formatted()) records"
        let facts = [device.systemBuild.map { "Build \($0)" }, start == end ? start : "\(start) – \(end)", records].compactMap { $0 }
        let applications = reported.applications.prefix(2).map(AppCatalog.shared.name(for:))
        let used = "Most used: " + (applications.isEmpty ? "none reported" : applications.joined(separator: ", "))
        var row = SettingsPage.Row(
            "devices.\(device.id)", kind, note: facts.joined(separator: " · ") + "\n" + used, keywords: [device.label ?? ""] + applications,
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
        let keywords: [Permission: [String]] = [
            .screenRecording: ["capture", "screenshot", "screen"], .accessibility: ["keyboard", "typing", "clicks", "accessibility"],
            .microphone: ["mic", "audio", "sound", "voice"], .systemAudio: ["sound", "audio", "speaker"],
            .fullDiskAccess: ["files", "folders", "devices"], .contacts: ["people", "names", "address book"],
            .notifications: ["alerts", "banner", "reminder"],
        ]
        let rows = Permission.allCases.map { permission in
            SettingsPage.Row(
                "permissions.\(permission.rawValue)", permission.settingsPlace,
                note: [permission.purpose, permission.advice(in: monitor.state(of: permission))].compactMap { $0 }.joined(separator: " "),
                keywords: ["privacy", "security", "access", "allow", "permission"] + (keywords[permission] ?? []),
                control: .status({
                    let isGranted = !monitor.missing.contains(permission)
                    // Allowing shows the system's request where it still shows one, else the
                    // list in System Settings; what is allowed is taken away there.
                    return SettingsPage.Status(
                        isGood: isGranted, text: isGranted ? "Allowed" : "Not Allowed",
                        buttonTitle: isGranted ? "Open \(SystemSettingsNames.systemSettings)" : "Allow…"
                    )
                }, action: { monitor.allow(permission) })
            )
        }
        var unreadable = SettingsPage.Row("permissions.nowPlaying", "Now Playing can’t be read on this version of macOS.", keywords: ["music", "media"])
        unreadable.symbol = ("exclamationmark.triangle.fill", .systemOrange)
        return SettingsPage(
            id: .permissions, title: "Permissions", symbolName: "hand.raised", keywords: ["privacy", "security", "access", "allow"],
            groups: [
                SettingsPage.Group(
                    id: "permissions.list",
                    footer: "Computer History keeps working without a permission and records what it can. Each permission is given in \(SystemSettingsNames.systemSettings).",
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
        return SettingsPage(id: .shortcuts, title: "Shortcuts", symbolName: "keyboard", keywords: ["keyboard", "hotkey", "key"], groups: [
            SettingsPage.Group(id: "shortcuts.keys", content: .rows([
                SettingsPage.Row(
                    "shortcuts.search", "Search Computer History", keywords: ["hotkey", "keyboard", "open", "timeline", "overlay"],
                    control: .shortcut(get: { preferences.timelineShortcut }, set: { preferences.timelineShortcut = $0 }, default: .defaultTimeline)
                ),
                SettingsPage.Row(
                    "shortcuts.marker", "Add Marker", keywords: ["hotkey", "keyboard", "bookmark", "flag", "mark"],
                    control: .shortcut(get: { preferences.markerShortcut }, set: { preferences.markerShortcut = $0 }, default: .defaultMarker)
                ),
            ])),
            SettingsPage.Group(id: "shortcuts.scroll", content: .rows([
                SettingsPage.Row(
                    "shortcuts.scroll", "Use Control + Option + Scroll to open Computer History", keywords: ["trackpad", "mouse", "gesture", "wheel"],
                    control: .toggle(isOn: { preferences.opensWithScrollGesture }) { isOn, _ in preferences.opensWithScrollGesture = isOn }
                ),
            ])),
        ])
    }
}
