import AppKit
import OSLog

extension SettingsCatalog {
    var general: SettingsPage {
        let preferences = services.preferences
        let system = services.settingsSystem
        let s = strings, k = strings.words
        let monitor = services.permissions
        let reminder = SettingsPage.Row(
            "general.reminder", s(.init("Remind me after recording has been paused for an hour", comment: "In Settings, General: a switch that sends a notification once recording has been paused for an hour.")), searchTitle: s(.init("Pause Reminder", comment: "In Settings, General: the short name of the switch that reminds the user after recording has been paused for an hour, shown as a search result.")),
            keywords: k(.init("notification, pause, resume, alert, reminder", comment: "Search words for the pause reminder in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            control: .toggle(isOn: { preferences.remindsWhenPaused }) { isOn, _ in preferences.remindsWhenPaused = isOn }
        )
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
        local.image = .icon {
            system.privacyIcon() ?? NSImage(systemSymbolName: "hand.raised.square.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [.white, .systemBlue]))
        }
        var excluded = SettingsPage.AppList(
            rowPrefix: "general.excludedApps.", chosen: { preferences.excludedBundleIDs },
            add: { preferences.excludedBundleIDs.formUnion($0) }, remove: { preferences.excludedBundleIDs.subtract($0) }, isEnabled: { true },
            empty: s(Self.noApps), prompt: s(.init("Select apps to exclude from recordings.", comment: "In Settings, General: the sentence at the top of the sheet that adds apps to the list of excluded apps.")),
            addTitle: { name in s(.init("Exclude \(LocalizedText.quoted(name))…", comment: "In Settings’ search: the result for an app that is not excluded, which opens the sheet that adds apps to Excluded Apps with that app selected. The placeholder is the app’s name in quotation marks.")) },
            icons: apps, strings: strings
        )
        excluded.ask = system.ask
        let deleting = s(.init("Deleting Recordings…", comment: "In Settings, General: beside an app in the list Excluded Apps, with a spinner, while what was recorded of it is being deleted."))
        excluded.activity = { [services] in services.appsBeingDeleted.contains($0.lowercased()) ? deleting : nil }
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
                            try OpenAtLogin.set(isOn, preferences: preferences, system: system)
                        } catch {
                            guard let window = view.window else { return }
                            Task { _ = await system.ask(NSAlert(error: error), window) }
                        }
                    }
                ),
                SettingsPage.Row(
                    "general.dock", s(.init("Show in \(s(.dock))", comment: "In Settings, General: a switch that shows the app’s icon in the Dock. The placeholder is the Dock’s name as the Finder shows it; where your language would change the name’s form in this sentence, word the sentence so that the name stands alone.")), keywords: k(.init("icon, app switcher, menu bar", comment: "Search words for the switch Show in Dock in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .toggle(isOn: { preferences.showsInDock }) { isOn, _ in preferences.showsInDock = isOn }
                ),
            ])),
            SettingsPage.Group(id: "general.timeline", content: .rows([
                SettingsPage.Row(
                    "general.cinemaMode", s(.init("settings.timeline", defaultValue: "Timeline", comment: "In Settings, General: the title over the two pictures that choose how the timeline shows a recording, filling the screen or in Cinema Mode.")),
                    searchTitle: s(Self.cinemaMode),
                    note: s(.init("Press \(KeyCommand.toggleCinemaMode.spelledOut({ s($0) }, joinedBy: s(KeyCommand.separator))) in the timeline to switch.", comment: "In Settings, General: the note under the title Timeline, over the two pictures Full Screen and Cinema Mode. The placeholder is the key combination spelled out in words, such as Control-Option-T.")),
                    keywords: k(.init("cinema, theater, movie, full screen, reflection, dark, room, picture", comment: "Search words for the choice between Full Screen and Cinema Mode in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                    control: .pictures([
                        SettingsPage.Picture(id: "fullScreen", title: s(.init("Full Screen", comment: "In Settings, General: the name under the picture of the timeline whose recording fills the screen, the other choice than Cinema Mode."))) { [examples] in examples.timeline(in: .fullScreen) },
                        SettingsPage.Picture(id: "cinema", title: s(Self.cinemaMode)) { [examples] in examples.timeline(in: .cinema) },
                    ], selection: { preferences.isCinemaModeEnabled ? 1 : 0 }) { preferences.isCinemaModeEnabled = $0 == 1 }
                ),
            ])),
            SettingsPage.Group(id: "general.reminder", content: .rows(notificationRows(for: reminder))),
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
        ] + storageGroups, refreshes: [(AppCatalog.didChangeNotification, apps), (.permissionsDidChange, monitor), (.libraryDidFinishCleanup, services.library), (.appsBeingDeletedDidChange, services)], willAppear: { monitor.check() })
    }

    private static let cinemaMode = LocalizedStringResource("settings.cinemaMode", defaultValue: "Cinema Mode", comment: "In Settings, General: the name under the picture of the timeline in Cinema Mode, where the recording stands above the controls in a dark room, and the name search shows for the choice. Use the name of the command Cinema Mode in the timeline’s More menu.")

    /// What a list of apps says while it is empty.
    static let noApps = LocalizedStringResource("No Apps", comment: "In Settings, what a list of apps the user chose shows when it is empty.")

    private static let cannotUndo = LocalizedStringResource("You can’t undo this action.", comment: "In Settings, General: the warning in an alert before recordings are deleted, alone or as the alert’s last sentence.")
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
        // the question finds it: events and states the log still holds, and frames being saved.
        await services.activity.settle()
        await services.audio.settle()
        await services.capture.sealForViewing()
        // An app taken off the list meanwhile (Undo) is recorded again, and is not offered.
        let bundleIDs = Self.stillExcluded(bundleIDs, preferences: services.preferences)
        guard !bundleIDs.isEmpty else { return }
        // A question that fails offers all the same: the deletion says what it could not do.
        if (try? await services.library.holdsRecordings(ofApps: Set(bundleIDs))) == false { return }
        await askToDeleteRecordings(of: bundleIDs, services: services, apps: apps, strings: s, window: window)
    }

    /// The apps of `bundleIDs` that are excluded now.
    private static func stillExcluded(_ bundleIDs: [String], preferences: Preferences) -> [String] {
        let excluded = preferences.excludedBundleIDs.appIdentifiers
        return bundleIDs.filter { excluded.contains($0.lowercased()) }
    }

    /// The offer of `offerToDeleteRecordings`, whatever the library holds of the apps.
    /// - Parameter hasUnnamedFiles: Whether the offer also asks about recordings that nothing
    ///   tells the apps of; `nil` when the library says it.
    static func askToDeleteRecordings(
        of bundleIDs: [String], services: AppServices, apps: AppCatalog, strings s: SettingsStrings, window: NSWindow, hasUnnamedFiles: Bool? = nil
    ) async {
        let ask = services.settingsSystem.ask
        let names = bundleIDs.map { LocalizedText.quoted(apps.name(for: $0)) }.formatted(.list(type: .and))
        let offer = NSAlert()
        offer.messageText = s(.init("Delete earlier recordings of \(names)?", comment: "In Settings, General: the title of the alert shown after apps were added to Excluded Apps, which offers to delete what was recorded of them. The placeholder is the apps’ names, each in quotation marks, as a list: “Safari” and “Mail”."))
        let deleted = bundleIDs.count == 1
            ? s(.init(
                "Every picture that shows the app and everything else recorded from it will be deleted, including markers and microphone recordings.",
                comment: "In Settings, General: the first sentence of the alert that offers to delete what was recorded of one app just added to Excluded Apps: what is deleted."
            ))
            : s(.init(
                "Every picture that shows one of the apps and everything else recorded from them will be deleted, including markers and microphone recordings.",
                comment: "In Settings, General: the first sentence of the alert that offers to delete what was recorded of several apps just added to Excluded Apps: what is deleted."
            ))
        var last: [String] = []
        // Sound recorded before each app had a track of its own holds every app together.
        if let mixed = try? await services.library.mixedSoundCount(ofApps: Set(bundleIDs)), mixed > 0 {
            last.append(s(.init(
                "Sound recorded with an earlier version of \(LocalizedText.appName) holds every app together, so it can’t be deleted; it stays silent where the apps played or used your microphone.",
                comment: "In Settings, General: a sentence added to the alert that offers to delete the earlier recordings of apps just excluded, when some of their sound was recorded before each app had a sound track of its own. The placeholder is the name of this app."
            )))
        }
        last.append(s(Self.cannotUndo))
        // What nothing tells the apps of is the user's to decide, before anything goes. When the
        // library cannot say whether there is any, the user is asked all the same.
        let asksAboutUnnamed: Bool
        if let hasUnnamedFiles { asksAboutUnnamed = hasUnnamedFiles } else {
            asksAboutUnnamed = (try? await services.library.mayHoldUnnamedFiles(before: Date())) ?? true
        }
        if asksAboutUnnamed {
            offer.showsSuppressionButton = true
            offer.suppressionButton?.title = s(.init("Also delete recordings from unknown apps", comment: "In Settings, General: the checkbox, off at first, of the alert that offers to delete what was recorded of apps just excluded. It shows when the library’s folder holds recordings that the library has no record of, as after it was restored from a backup, so that nothing tells which apps they’re from, and deletes them too."))
        }
        offer.informativeText = LocalizedText.sentences([deleted] + last)
        offer.addButton(withTitle: s(.init("settings.excludedApps.keep", defaultValue: "Keep", comment: "In Settings, General: the default button of the alert that offers to delete the earlier recordings of apps just excluded; it keeps them.")))
        offer.addButton(withTitle: s(.delete))
        offer.buttons[1].hasDestructiveAction = true
        guard await ask(offer, window) == .alertSecondButtonReturn else { return }
        // Only what was recorded while the apps were excluded can go: an app taken off the list
        // while the alert was open is kept.
        let bundleIDs = Self.stillExcluded(bundleIDs, preferences: services.preferences)
        guard !bundleIDs.isEmpty else { return }
        // Try Again deletes what was recorded until the user confirmed, and nothing after it.
        let moment = Date()
        let takesUnnamedFiles = asksAboutUnnamed && offer.suppressionButton?.state == .on
        let delete = { await services.deleteRecordings(ofApps: Set(bundleIDs), at: moment, takingUnnamedFiles: takesUnnamedFiles) }
        await tellDeletionProblems(
            after: await delete(), retrying: delete, services: services, strings: s,
            ask: { await ask($0, window) }
        )
    }

    /// Tells, in one alert, why recordings that the user asked to delete are left: of this
    /// deletion, which has only those that its request could not keep, and of every request
    /// whose problems the user was not told of. They count as told once the user answered.
    /// "Try Again" runs the requests again; one that could not be stored is asked for again
    /// (`retrying`).
    static func tellDeletionProblems(
        after deletion: RecordingsDeletion = RecordingsDeletion(), retrying: @escaping () async -> RecordingsDeletion = { RecordingsDeletion() },
        services: AppServices, strings s: SettingsStrings, ask: @MainActor (NSAlert) async -> NSApplication.ModalResponse
    ) async {
        var deletion = deletion
        while true {
            // When the problems cannot be read, the user is told that some may be left.
            let untold: [Library.UntoldDeletionProblem]
            var unread: [RecordingsDeletion.Problem] = []
            do { untold = try await services.library.untoldDeletionProblems() } catch {
                Logger(subsystem: "Library", category: "Deletion").error("Could not read the problems of deletions: \(String(describing: error))")
                untold = []
                unread = [.recordsNotDeleted]
            }
            let problems = deletion.problems + unread + untold.flatMap(\.problems)
            guard !problems.isEmpty else { return }
            let answer = await ask(deletionAlert(for: problems, strings: s))
            try? await services.library.markTold(untold)
            guard answer == .alertSecondButtonReturn else { return }
            if deletion.problem == .notDeleted {
                deletion = await retrying()
            } else {
                await services.retryDeletions()
                deletion = RecordingsDeletion()
            }
        }
    }

    static func deletionAlert(for problems: [RecordingsDeletion.Problem], strings s: SettingsStrings) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.addButton(withTitle: s(.ok))
        // Only the data that finds pictures is left, which the library tries again to remove.
        if problems.allSatisfy({ $0 == .pictureDataNotRemoved }) {
            alert.messageText = LocalizedText.sentences(reasons(problems, strings: s))
            return alert
        }
        alert.messageText = problems.contains(.notDeleted)
            ? s(.init("The Recordings Couldn’t Be Deleted", comment: "In Settings, General: the title of the alert when no recordings could be deleted."))
            : s(.init("Some Recordings Couldn’t Be Deleted", comment: "In Settings, General: the title of the alert when deleting recordings succeeded only in part."))
        alert.informativeText = LocalizedText.sentences(reasons(problems, strings: s))
        alert.addButton(withTitle: s(.init("settings.excludedApps.tryAgain", defaultValue: "Try Again", comment: "In Settings, General: the button that retries deleting recordings after a failure.")))
        return alert
    }

    /// What an alert says of a failure whose cause the user can do nothing about; the log has the cause.
    static let unexpectedError = LocalizedStringResource("An unexpected error occurred.", comment: "In Settings: in an alert, when an operation failed for a reason the user can do nothing about.")

    /// Why recordings are still there, a sentence each, each said once.
    static func reasons(_ problems: [RecordingsDeletion.Problem], strings s: SettingsStrings) -> [String] {
        var reasons: [String] = []
        for problem in problems {
            let reason = switch problem {
            case .chunksBeingWritten:
                s(.init("Pictures that were still being saved are deleted when you try again.", comment: "In Settings, General: in the alert shown when part of the recordings of apps just excluded couldn’t be deleted, because pictures of the screen were still being saved."))
            case .soundBeingRecorded:
                s(.init("Sound that was still being recorded is deleted when you try again.", comment: "In Settings, General: in the alert shown when part of the recordings of apps just excluded couldn’t be deleted, because sound was still being recorded."))
            case .filesNotRemoved:
                s(.init("Some recording files couldn’t be removed.", comment: "In Settings, General: the alert when files remain on disk after deleting recordings."))
            case .spaceNotReclaimed:
                s(.init("Some disk space couldn’t be freed up.", comment: "In Settings, General: the alert when the library couldn’t return space to the disk after deleting recordings."))
            case .searchIndexNotUpdated:
                s(.init("The search index couldn’t be updated.", comment: "In Settings, General: the alert when removing deleted text from the search index failed."))
            case .notDeleted:
                s(.init("The recordings are still in the library.", comment: "In Settings, General: the alert when Delete All Recordings failed before removing any records."))
            case .pictureDataNotRemoved:
                s(.init("Some picture data couldn’t be removed.", comment: "In Settings, General: the alert when the data used to search pictures remains after deleting recordings."))
            case .recordsNotDeleted, .appsNotIdentified:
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
                            guard let window = view.window else { revert(); return }
                            Task {
                                if !(await Self.setRetention(periods[index], preferences: preferences, ask: services.settingsSystem.ask, strings: s, window: window)) { revert() }
                            }
                        }
                    ),
                    SettingsPage.Row(
                        "general.storage.deleteAll", s(.init("settings.recordings", defaultValue: "Recordings", comment: "In Settings, General: the label of the row whose button deletes all recordings.")),
                        searchTitle: s(Self.deleteAllRecordingsTitle),
                        keywords: k(.init("erase, reset, remove, clear, wipe, trash, delete, data", comment: "Search words for the button Delete All Recordings in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .button(title: s(.init("Delete All Recordings…", comment: "In Settings, General: a button that asks whether to delete all recordings, then deletes them.")), isDestructive: true) { view in
                            guard let window = view.window else { return }
                            Task { await Self.deleteAllRecordings(services: services, strings: s, window: window) }
                        }
                    ),
                ]),
                keywords: k(.init("disk, space, library, data", comment: "Search words for the Storage group of Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
            ),
        ]
    }

    static func setRetention(_ period: RetentionPeriod, preferences: Preferences, ask: SettingsSystem.Ask, strings s: SettingsStrings, window: NSWindow, now: Date = Date()) async -> Bool {
        let old = preferences.retentionPeriod
        guard period != old else { return true }
        guard let cutoff = period.cutoff(from: now), cutoff > (old.cutoff(from: now) ?? .distantPast) else {
            preferences.setRetention(period, cutoff: period.cutoff(from: now))
            return true
        }
        let alert = NSAlert()
        let date = cutoff.formatted(Date.FormatStyle(date: .long, time: .omitted, capitalizationContext: .middleOfSentence))
        alert.messageText = s(.init(
            "Recordings from before \(date) will be deleted.",
            comment: "In Settings, General: confirmation when recordings will be kept for less time. The placeholder is the cutoff date."
        ))
        alert.informativeText = s(Self.cannotUndo)
        alert.addButton(withTitle: s(.delete))
        alert.addButton(withTitle: s(.cancel))
        alert.buttons.first?.hasDestructiveAction = true
        guard await ask(alert, window) == .alertFirstButtonReturn else { return false }
        preferences.setRetention(period, cutoff: cutoff)
        return true
    }

    static func deleteAllRecordings(services: AppServices, strings s: SettingsStrings, window: NSWindow) async {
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
        let ask = services.settingsSystem.ask
        guard await ask(alert, window) == .alertFirstButtonReturn else { return }
        let moment = Date()
        let deletion = await services.deleteAllRecordings(at: moment)
        await tellDeletionProblems(
            after: deletion, retrying: { await services.deleteAllRecordings(at: moment) }, services: services, strings: s, ask: { await ask($0, window) }
        )
    }
}
