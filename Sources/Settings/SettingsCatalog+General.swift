import AppKit
import OSLog

extension SettingsCatalog {
    var general: SettingsPage {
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
        ] + storageGroups, refreshes: [(.permissionsDidChange, monitor), (.libraryDidDeleteRecordings, nil)], willAppear: { monitor.check() })
    }

    /// What a list of apps says while it is empty.
    static let noApps = LocalizedStringResource("No Apps", comment: "In Settings, what a list of apps the user chose shows when it is empty.")

    private static let deleteAllRecordingsTitle = LocalizedStringResource("Delete All Recordings", comment: "In Settings, General: the button of the alert that deletes all recordings, and the name search shows for the row whose button asks first.")

    /// The group of General that lists the excluded apps.
    static let excludedAppsGroup = "general.excludedApps"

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
}
