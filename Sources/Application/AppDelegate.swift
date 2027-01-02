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
    private let launch = AppLaunch()
    /// The Recording switch also governs a user's quit while the library opens.
    private var preferencesAtLaunch: Preferences?
    /// A link takes precedence over a request to reopen at no particular time.
    private enum Opening {
        case link(LibraryLink)
        case reopen
    }
    private var opening: Opening?
    private let linkOpening = LinkOpening()
    private let logger = Logger(subsystem: "Application", category: "AppDelegate")
    /// How long quitting may take. Longer than the time a frame's text may take to read.
    private static let terminationTimeLimit: DispatchTimeInterval = .seconds(15)
    private enum Termination {
        case running, waiting, replied
    }
    private var termination = Termination.running

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The names System Settings gives its lists are read from its bundles once, here
        // and away from the main thread, before any menu or pane shows them.
        Task.detached(priority: .utility) { SystemSettingsNames.load() }
        // A touch screen's lost lift must not leave AppKit holding every later tap.
        TouchFilter.start()
        // A notification that launched the app can be answered while the library opens.
        _ = notices
        #if DEBUG
        let preferences = Preferences(defaults: stage?.preferencesStore ?? walkthrough?.preferences ?? .standard)
        if stage != nil { preferences.prepareForStage() }
        #else
        let preferences = Preferences()
        #endif
        preferencesAtLaunch = preferences
        launch.start(
            open: { try await Library.open(at: { .standard }, device: { .current }) },
            prepare: { [self] in try await prepare($0, preferences: preferences) },
            finish: finishLaunch
        )
    }

    private func prepare(_ library: Library, preferences: Preferences) async throws -> AppServices {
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
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        await AppCatalog.shared.restore(from: library, sources: system.applications)
        return services
    }

    private func finishLaunch(_ result: Result<AppServices, any Error>) {
        preferencesAtLaunch = nil
        do {
            services = try result.get()
        } catch {
            // Nothing is recorded: without the library there is nowhere to keep it.
            logger.fault("Could not open the library: \(error)")
            let alert = LibraryOpenAlert(error, folder: LibraryLocation.standard.directory)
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

        let preferences = services.preferences
        // The menu opens Settings and About, which need the services.
        NSApp.mainMenu = MainMenu.make(target: self, aboutAction: #selector(openAbout), settingsAction: #selector(openSettings as () -> Void))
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
            setApps: { [preferences, services] list, apps in
                switch list {
                case "excluded": preferences.excludedBundleIDs = apps
                case "notsuggested": preferences.audioNotSuggestedBundleIDs = apps
                case "deleting": services?.setAppsBeingDeleted(apps)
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
            setRecentIndexing: { [services] name in
                guard let services else { return false }
                switch name {
                case "indexing": services.recentIndexing.stageProgress = .init(fraction: 0.4, isPicturesOnly: false)
                case "pictures": services.recentIndexing.stageProgress = .init(fraction: 0.4, isPicturesOnly: true)
                case "library": services.recentIndexing.stageProgress = nil
                default: return false
                }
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
                services.capture.show(state)
                return true
            },
            setSoundFailure: { [services] name in
                let states: [String: CapturePipeline.Storage] = ["save": .notStoring(nil), "full": .notStoring(.diskFull), "none": .storing]
                guard let services, let state = states[name] else { return false }
                services.audio.show(state)
                return true
            }
        )
        #endif

        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPreferences() }
        }
        applyPreferences()
        OpenAtLogin.carry(preferences: preferences, system: services.settingsSystem)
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

        // Old recordings are removed at launch and then a few times a day. A deletion that
        // quitting cut off goes on first, and what it could not do is told.
        let firstPass = services.startRetention()
        Task { [foreground] in
            await firstPass.value
            await SettingsCatalog.tellDeletionProblems(services: services, strings: .app, ask: { foreground.runModal($0) })
        }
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
        indexRecordedText(atLaunch: true)
        switch opening {
        case .link(let link): open(link)
        case .reopen: openForReopen()
        case nil: break
        }
        opening = nil
    }

    /// Brings shortcuts, the Dock icon and agents' access in line with the preferences.
    private func applyPreferences() {
        let preferences = services.preferences
        // Also pick up a value already in the defaults when applying preferences.
        preferences.agentExclusions.set(preferences.excludedBundleIDs)
        foreground.showsInDock = preferences.showsInDock
        #if DEBUG
        // On the stage the user's shortcuts and scrolling are the user's own: they open nothing.
        if stage == nil && walkthrough == nil { applyShortcuts() }
        #else
        applyShortcuts()
        #endif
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
    /// background priority, and at utility priority when it takes too long.
    private func indexRecordedText(atLaunch: Bool = false) {
        Task(priority: .background) { [library = services.library] in
            await library.recoverReplacedText(atLaunch: atLaunch)
            try? await library.indexWords()
        }.raiseWhenLate(on: ContinuousClock())
        Task(priority: .background) { [index = services.semanticIndex] in await index.indexRecent() }.raiseWhenLate(on: ContinuousClock())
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
        guard termination == .running, let url = urls.last else { return }
        guard let link = LibraryLink(url: url) else {
            logger.notice("Not a link of the library: \(url, privacy: .private)")
            NSSound.beep()
            return
        }
        if timelineWindowController == nil { opening = .link(link) } else { open(link) }
    }

    private func open(_ link: LibraryLink) {
        let library = services.library
        linkOpening.open(find: { try await library.date(of: link) }) { [self] found in
            let date: Date?
            switch found {
            case .success(let found): date = found
            case .failure(let error):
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
        guard termination == .running else { return false }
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
        guard termination == .running else { return }
        if foreground.hasOpenWindow {
            foreground.bringForward()
        } else if let timelineWindowController {
            timelineWindowController.show()
        } else if opening == nil {
            opening = .reopen
        }
    }

    #if DEBUG
    /// Opens an alert of the app's notifications on the stage, as a click on the notification
    /// opens it: `pause`, or `offer` and the bundle identifier of a running app.
    private func openAlertOnStage(_ name: String) -> String {
        let words = name.split(separator: " ").map(String.init)
        switch words.first {
        case "pause" where words.count == 1:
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
            // Return the command's result before the modal loop waits for the next command.
            stage?.later { [foreground] in _ = foreground.runModal(LibraryOpenAlert(error, folder: LibraryLocation.standard.directory).make()) }
        case "deletion":
            let problems = words.dropFirst().compactMap(RecordingsDeletion.Problem.init(rawValue:))
            guard !problems.isEmpty, problems.count == words.count - 1, let window = settingsWindowController.window, window.isVisible else {
                return "deletion <problem> …, with Settings open"
            }
            let alert = SettingsCatalog.deletionAlert(for: problems, strings: .app)
            Task { [services] in _ = await services!.settingsSystem.ask(alert, window) }
        case "excluded":
            // The offer to delete what was recorded of an app just excluded, on Settings' window,
            // whatever the stage's library holds of it.
            guard words.count == 2 || words.count == 3 && words[2] == "unknown", let window = settingsWindowController.window, window.isVisible else {
                return "excluded <bundle identifier> [unknown], with Settings open"
            }
            let services = services!
            Task { await SettingsCatalog.askToDeleteRecordings(of: [words[1]], services: services, apps: .shared, strings: .app, window: window, hasUnnamedFiles: words.count == 3) }
        default:
            return "alert pause, alert offer <bundle identifier>, alert excluded <bundle identifier> [unknown], alert deletion <problem> …, or alert library <cause>"
        }
        return "ok"
    }
    #endif

    /// Tells the system, once, that the app may exit.
    private func replyToTermination() {
        guard termination == .waiting else { return }
        termination = .replied
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch termination {
        case .waiting: return .terminateLater
        case .replied: return .terminateNow
        case .running: break
        }
        guard let enabled = services?.recording.isRecordingEnabled ?? preferencesAtLaunch?.isRecordingEnabled else { return .terminateNow }
        // Quitting stops recording, so the user who quits from the app is asked first; a Debug
        // build whose owner has ended asks no one.
        #if DEBUG
        let isOwnersEnd = DebugLaunch.ownerHasEnded.withLock { $0 }
        #else
        let isOwnersEnd = false
        #endif
        if !isOwnersEnd, QuitConfirmation.asks(about: NSAppleEventManager.shared().currentAppleEvent, recordingIsEnabled: enabled) {
            launch.isConfirmingQuit = true
            let choice = QuitConfirmation.ask(through: foreground)
            launch.isConfirmingQuit = false
            switch choice {
            case .quit: break
            case .keepRecording: return .terminateCancel
            case .cancel: return .terminateCancel
            }
        }
        if let opening = launch.stop() {
            return terminate { await opening.value }
        }
        guard let services else { return .terminateNow }
        retentionTimer?.invalidate()
        indexingTimer?.invalidate()
        services.beginTermination()
        // The app's windows are closed by the system as it exits; the overlay is closed first,
        // with its popovers, whose windows only the popovers may close.
        timelineWindowController?.close(animated: false)
        return terminate { await services.finishTermination() }
    }

    private func terminate(after finish: @escaping () async -> Void) -> NSApplication.TerminateReply {
        termination = .waiting
        // Leave anything still open after the limit for the next launch to repair.
        // Time it on the main queue so work that holds every task thread cannot delay it.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.terminationTimeLimit) { [weak self] in
            MainActor.assumeIsolated { self?.replyToTermination() }
        }
        Task {
            await finish()
            replyToTermination()
        }
        return .terminateLater
    }
}
