import AppKit
import OSLog

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var services: AppServices!
    private var statusItemController: StatusItemController!
    private var timelineWindowController: TimelineWindowController!
    private lazy var settingsWindowController = SettingsWindowController(services: services)
    private let scrollGestureMonitor = ScrollGestureMonitor()
    /// Has the scroll gesture taken by an event tap once the Accessibility permission allows it.
    private var permissionsObserver: (any NSObjectProtocol)?
    /// How every window the app opens comes in front of the user, and the app's place in
    /// the menu bar and the Dock.
    #if DEBUG
    /// The display and the commands that stand in for the user's screen and hands, when the
    /// launch arguments ask for them (`Stage`).
    private let stage = Stage.requested()
    private lazy var walkthrough = stage == nil ? Stage.walkthrough() : nil
    private lazy var foreground = Foreground(system: stage?.foregroundSystem ?? .real)
    #else
    private let foreground = Foreground(system: .real)
    #endif
    /// The app's notifications and the alerts their clicks open. It is the notification
    /// centre's delegate from launch, so that a click that started the app is answered.
    #if DEBUG
    private lazy var notices = Notices(center: stage?.noticeCenter ?? .system, alerts: .through(foreground))
    #else
    private lazy var notices = Notices(center: .system, alerts: .through(foreground))
    #endif
    private var pauseReminder: PauseReminder?
    private var audioOffer: AudioOffer?
    private var retentionTimer: Timer?
    private var indexingTimer: Timer?
    /// The link that opened the app, opened once the app has launched.
    private var linkAtLaunch: LibraryLink?
    private let logger = Logger(subsystem: "Application", category: "AppDelegate")
    /// How long quitting may take. Longer than the time a frame's text may take to read.
    private static let terminationTimeLimit: DispatchTimeInterval = .seconds(15)
    /// Whether the system has been told that the app may exit.
    private var hasRepliedToTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The names System Settings gives its lists are read from its bundles once, here
        // and away from the main thread, before any menu or pane shows them.
        Task.detached(priority: .utility) { SystemSettingsNames.load() }
        Task { await launch() }
    }

    private func launch() async {
        #if DEBUG
        let preferences = Preferences(defaults: stage?.preferencesStore ?? walkthrough?.preferences ?? .standard)
        if stage != nil { preferences.prepareForStage() }
        #else
        let preferences = Preferences()
        #endif
        do {
            let library = try Library(location: .standard)
            await ChunkRecovery.sealInterruptedChunks(in: library)
            await SoundRecorder.endInterruptedSounds(in: library)
            var system = SystemSources.real
            #if DEBUG
            // A Debug build records nothing real, however it was launched and whatever its
            // switches say: its recorders have no screen, sound or activity to read.
            system = system.recordingNothing()
            if let permissions = stage?.permissionSystem ?? walkthrough?.permissions { system.permissions = permissions }
            if walkthrough != nil, ProcessInfo.processInfo.environment[LibraryLocation.directoryEnvironmentKey] != nil,
               ProcessInfo.processInfo.environment["WALKTHROUGH_MARKED_FRAME"] == "1" {
                try await Stage.addMarkedFrame(to: library)
            }
            if stage != nil, UserDefaults.standard.bool(forKey: Stage.reduceMotionArgument) {
                system.motion = .system(reducesMotion: { true })
            }
            #endif
            services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
            // The menu opens Settings and About, which need the services.
            NSApp.mainMenu = MainMenu.make(target: self, aboutAction: #selector(openAbout), settingsAction: #selector(openSettings as () -> Void))
            await AppCatalog.shared.restore(from: library, sources: system.applications)
        } catch {
            // Nothing is recorded: without the library there is nowhere to keep it.
            logger.fault("Could not open the library: \(error)")
            let alert = LibraryOpenAlert(error)
            if foreground.runModal(alert.make()) == .alertSecondButtonReturn {
                switch alert.remedy {
                case .storage: NSWorkspace.shared.open(SystemSettingsNames.storageURL)
                case .folder: NSWorkspace.shared.activateFileViewerSelecting([LibraryLocation.standard.directory])
                case nil: break
                }
            }
            NSApp.terminate(nil)
            return
        }

        timelineWindowController = TimelineWindowController(services: services, foreground: foreground)
        timelineWindowController.onOpenSettings = { [weak self] in self?.openSettings(at: $0) }
        statusItemController = StatusItemController(services: services)
        statusItemController.onOpenTimeline = { [weak self] in self?.timelineWindowController.show() }
        statusItemController.onToggleMarker = { [weak self] in self?.timelineWindowController.toggleMarker() }
        statusItemController.onOpenSettings = { [weak self] in self?.openSettings(at: $0) }
        scrollGestureMonitor.onScroll = { [weak self] in self?.timelineWindowController.takeScroll($0) ?? false }
        permissionsObserver = NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: services.permissions, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrollGestureMonitor.permissionsDidChange() }
        }
        #if DEBUG
        stage?.actions = Stage.Actions(
            openTimeline: { [weak self] in self?.timelineWindowController.show() },
            toggleMarker: { [weak self] in self?.timelineWindowController.toggleMarker() },
            openSettings: { [weak self] in self?.openSettings(at: $0) },
            statusMenu: { [statusItemController] in statusItemController!.menu },
            checkPermissions: { [services] in services!.permissions.check() },
            openAlert: { [weak self] name in self?.openAlertOnStage(name) ?? "no app" },
            setApps: { [preferences] list, apps in
                switch list {
                case "excluded": preferences.excludedBundleIDs = apps
                case "notsuggested": preferences.audioNotSuggestedBundleIDs = apps
                default: return false
                }
                return true
            },
            setModel: { [services] model, state in
                guard let services else { return false }
                let stores = ["search": services.searchModel, "pictures": services.pictureModel, "ranking": services.rerankerModel, "transcription": services.transcriptionModel]
                guard let store = stores[model] else { return false }
                switch state {
                case "absent": store.show(.notDownloaded)
                case "failed": store.show(.notDownloaded, error: .unavailable(status: 503))
                case "starting": store.show(.downloading(0))
                case "downloading": store.show(.downloading(0.4))
                case "paused": store.show(.waiting(0.4, .constrainedNetwork))
                case "cellular": store.show(.waiting(0.4, .expensiveNetwork))
                case "waiting": store.show(.waiting(0.4, .network))
                case "preparing": store.show(.installing)
                case "installed": store.show(.installed)
                default: return false
                }
                return true
            },
            setReadiness: { [services] name in
                guard let services else { return false }
                let done = IndexingProgress.Count(done: 26_576, total: 26_576)
                switch name {
                case "checking", "missing": services.stageIndexingProgress = IndexingProgress(text: done, speech: .checking, words: done, meaning: .checking, pictures: .checking)
                case "working":
                    services.stageIndexingProgress = IndexingProgress(
                        text: .init(done: 25_100, total: 26_576), speech: .counted(.init(done: 12, total: 14)), words: done,
                        meaning: .counted(.init(done: 9_000, total: 9_812)), pictures: .counted(.init(done: 23_576, total: 26_576))
                    )
                case "done":
                    services.stageIndexingProgress = IndexingProgress(text: done, speech: .counted(.init(done: 14, total: 14)), words: done, meaning: .counted(done), pictures: .counted(done))
                case "library": services.stageIndexingProgress = nil
                default: return false
                }
                services.stageMissingModels = name == "missing" ? [.speech, .pictures, .meaning, .ranking] : []
                return true
            },
            setShortcut: { [preferences] name, keys in
                guard let shortcut = ["timeline": GlobalShortcut.timeline, "marker": .marker][name] else { return false }
                switch keys {
                case "other": KeyboardShortcuts.setShortcut(.init(.j, modifiers: [.control, .option]), for: shortcut.name)
                case "reset": KeyboardShortcuts.reset(shortcut.name)
                default: return false
                }
                preferences.shortcutsDidChange()
                return true
            },
            setRecording: { [preferences] isOn in preferences.isRecordingEnabled = isOn },
            setSource: { [preferences] name, isOn in
                if name == "audio" {
                    preferences.audioRecording = isOn ? .on : .off
                } else {
                    guard let source = RecordingSwitch(rawValue: name) else { return false }
                    preferences.setRecords(source, isOn)
                }
                return true
            },
            setCaptureFailure: { [services] name in
                let states: [String: CaptureController.State] = ["start": .couldNotStart, "save": .couldNotSave(nil), "full": .couldNotSave(.diskFull)]
                guard let services, let state = states[name] else { return false }
                services.capture.showOnStage(state)
                return true
            }
        )
        #endif

        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPreferences() }
        }
        applyPreferences()
        let library = services.library
        pauseReminder = PauseReminder(
            preferences: preferences, permissions: services.permissions, notices: notices,
            pausedSince: {
                let device = DeviceIdentity.current
                guard let deviceID = try? await library.deviceID(identifier: device.identifier, model: device.model) else { return nil }
                return try? await library.recordingPauses(deviceID: deviceID).ongoingSince
            }
        )
        let audioOffer = AudioOffer(
            preferences: preferences, permissions: services.permissions, notices: notices, system: .real(activity: services.activity)
        )
        self.audioOffer = audioOffer
        services.activity.onRead = { readings, _ in audioOffer.update(readings) }
        // The log starts first, so the first frame finds the window in front on record.
        services.activity.start()
        services.capture.restart(after: .zero)
        services.scheduleWaitingWork()
        #if DEBUG
        // Isolated interface checks use disposable libraries and simulated permissions.
        if stage == nil && walkthrough == nil { services.downloadModels() }
        #else
        services.downloadModels()
        #endif
        services.audio.synchronize()
        Task { [importer = services.importer] in await importer.start() }
        Task { await services.askForContactsOnceThereArePeople() }

        // Old recordings are removed at launch and then a few times a day.
        services.startRetention()
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.services.applyRetention() }
        }
        // Text recorded since the last pass is indexed in batches: its words, and its
        // vectors, so that the embedding model is loaded now and then instead of staying
        // in memory all day. The pass at launch also makes the word index again when it
        // is missing. Opening search starts a pass too, at a higher priority.
        indexingTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.indexRecordedText() }
        }
        indexRecordedText()
        if let linkAtLaunch {
            self.linkAtLaunch = nil
            open(linkAtLaunch)
        }
    }

    /// Brings shortcuts, the Dock icon and agents' access in line with the preferences.
    private func applyPreferences() {
        let preferences = services.preferences
        foreground.showsInDock = preferences.showsInDock
        #if DEBUG
        // On the stage the user's shortcuts and scrolling are the user's own: they open nothing.
        if stage == nil && walkthrough == nil { applyShortcuts() }
        #else
        applyShortcuts()
        #endif
        services.agentExclusions.set(preferences.excludedBundleIDs)
        if preferences.allowsAgents { services.agents.start() } else { services.agents.stop() }
    }

    /// Brings the scroll gesture in line with the preferences, and gives the global shortcuts
    /// their actions once: KeyboardShortcuts registers whatever keys each has from then on.
    private func applyShortcuts() {
        if !handlesShortcuts {
            handlesShortcuts = true
            KeyboardShortcuts.onKeyDown(for: GlobalShortcut.timeline.name) { [weak self] in self?.timelineWindowController.toggle() }
            KeyboardShortcuts.onKeyDown(for: GlobalShortcut.marker.name) { [weak self] in self?.timelineWindowController.toggleMarker() }
        }
        scrollGestureMonitor.isEnabled = services.preferences.opensWithScrollGesture
    }
    private var handlesShortcuts = false

    /// Has the words and the meaning of text recorded since the last pass indexed, at
    /// background priority, as all indexing of what is recorded.
    private func indexRecordedText() {
        Task(priority: .background) { [library = services.library] in try? await library.indexWords() }
        Task(priority: .background) { [index = services.semanticIndex] in await index.indexRecent() }
    }

    /// About is a pane of Settings, with the acknowledgments in it.
    @objc private func openAbout() { openSettings(at: SettingsDestination(.about)) }

    @objc private func openSettings() { openSettings(at: nil) }

    /// Opens Settings, at a pane or a row of one when it is named.
    private func openSettings(at destination: SettingsDestination?) {
        settingsWindowController.show(through: foreground, at: destination)
    }

    /// Opens the overlay at the moment a link names (`LibraryLink`). A link that opens the
    /// app is opened once the app has launched.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.last else { return }
        guard let link = LibraryLink(url: url) else {
            logger.notice("Not a link of the library: \(url, privacy: .private)")
            NSSound.beep()
            return
        }
        if timelineWindowController == nil { linkAtLaunch = link } else { open(link) }
    }

    private func open(_ link: LibraryLink) {
        Task {
            let date: Date?
            do {
                date = try await services.library.date(of: link)
            } catch {
                logger.error("Could not find what a link names: \(error)")
                NSSound.beep()
                return
            }
            guard let date else {
                logger.notice("A link names nothing that is in the library: \(link.url(), privacy: .private)")
                NSSound.beep()
                return
            }
            logger.info("Opening a link at \(LibraryLink.format(date), privacy: .public)")
            timelineWindowController.show(date)
        }
    }

    /// A click on the Dock icon, or opening the app again, opens the overlay; while one of
    /// the app's windows is open, it only brings the app forward with its windows. A reopen
    /// that belongs to a click on a notification opens nothing: the click opens its alert.
    /// Which it is, is decided before anything is drawn.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        let sender = AppleEventSender(NSAppleEventManager.shared().currentAppleEvent)
        switch notices.reopened(by: sender, open: { [weak self] in self?.openForReopen() }) {
        case .click, .undecided: return false
        case .user:
            guard !foreground.hasOpenWindow else { return true }
            openForReopen()
            return false
        }
    }

    /// What the user's reopen opens: the overlay, or the app's open windows in front.
    private func openForReopen() {
        if foreground.hasOpenWindow { foreground.bringForward() } else { timelineWindowController?.show() }
    }

    #if DEBUG
    /// Opens an alert of the app's notifications on the stage, as a click on the notification
    /// opens it: `pause`, or `offer` and the bundle identifier of a running app.
    private func openAlertOnStage(_ name: String) -> String {
        let words = name.split(separator: " ").map(String.init)
        switch words.first {
        case "pause":
            guard let pauseReminder else { return "no reminder" }
            notices.openAlert(for: pauseReminder.notice())
        case "offer":
            guard words.count == 2, let audioOffer, let app = AudioOffer.System.real(activity: services.activity).app(words[1]) else {
                return "offer <bundle identifier of a running app>"
            }
            notices.openAlert(for: audioOffer.notice(for: app, identifier: AudioOffer.identifier(app: app.bundleID, useStart: Date())), whenEnded: true)
        case "library":
            let errors: [String: any Error] = [
                "full": SQLiteError(code: 13, message: "database or disk is full"), "damaged": SQLiteError(code: 26, message: "file is not a database"),
                "notPermitted": CocoaError(.fileWriteNoPermission), "other": CocoaError(.fileReadUnknown),
            ]
            guard words.count == 2, let error = errors[words[1]] else { return "library <full|damaged|notPermitted|other>" }
            _ = foreground.runModal(LibraryOpenAlert(error).make())
        case "pictureCleanup":
            guard let window = settingsWindowController.window, window.isVisible else { return "pictureCleanup, with Settings open" }
            let deletion = RecordingsDeletion(
                commit: .complete, deleted: .init(frames: 1), remaining: .zero,
                problems: [.pictureVectorsNotRemoved(error: CocoaError(.fileWriteNoPermission))]
            )
            let alert = SettingsCatalog.deletionAlert(for: deletion, forApps: true, strings: .app)
            Task { [services] in _ = await services!.settingsSystem.ask(alert, window) }
        case "excluded":
            // The offer to delete what was recorded of an app just excluded, on Settings' window,
            // whatever the stage's library holds of it.
            guard words.count == 2, let window = settingsWindowController.window, window.isVisible else { return "excluded <bundle identifier>, with Settings open" }
            let services = services!
            Task { await SettingsCatalog.askToDeleteRecordings(of: [words[1]], services: services, apps: .shared, strings: .app, window: window) }
        default:
            return "alert pause, alert offer <bundle identifier>, alert excluded <bundle identifier>, alert pictureCleanup, or alert library <cause>"
        }
        return "ok"
    }
    #endif

    /// Tells the system, once, that the app may exit.
    private func replyToTermination() {
        guard !hasRepliedToTermination else { return }
        hasRepliedToTermination = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let services else { return .terminateNow }
        // Quitting stops recording, so the user who quits from the app is asked first; a Debug
        // build whose owner has ended asks no one.
        #if DEBUG
        let isOwnersEnd = DebugLaunch.ownerHasEnded.withLock { $0 }
        #else
        let isOwnersEnd = false
        #endif
        if !isOwnersEnd, QuitConfirmation.asks(about: NSAppleEventManager.shared().currentAppleEvent, while: services.recording) {
            switch QuitConfirmation.ask(through: foreground) {
            case .quit: break
            case .keepRecording: return .terminateCancel
            case .cancel: return .terminateCancel
            }
        }
        // Agents are answered no more, and the socket goes with the app.
        services.agents.stop()
        retentionTimer?.invalidate()
        services.beginTermination()
        // The app's windows are closed by the system as it exits; the overlay is closed first,
        // with its popovers, whose windows only the popovers may close.
        // A quit while the app starts can come before the overlay is made.
        timelineWindowController?.close(animated: false)
        // The open movie and sound files are finished and the open spans are ended before exiting,
        // so nothing recorded is lost. The frames that wait for their text or pictures are
        // given up, the frame in work too, and stay waiting; and the whole of it has a time limit:
        // what is not on disk by then is found and put right at the next launch, and
        // nothing may keep the app from quitting. The limit is timed on the main thread's
        // own queue, not by a task: tasks share threads, and work that holds them all
        // would hold the limit's task as well.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.terminationTimeLimit) { [weak self] in
            MainActor.assumeIsolated { self?.replyToTermination() }
        }
        Task {
            await services.finishDeletions()
            await services.capture.endCapture()
            await services.audio.stop()
            await services.activity.shutDown()
            await services.capture.finishFrameInWork()
            await services.importer.finishTermination()
            // What the library gathered is committed: closing it does not wait for the interval.
            try? await services.library.close()
            replyToTermination()
        }
        return .terminateLater
    }
}
