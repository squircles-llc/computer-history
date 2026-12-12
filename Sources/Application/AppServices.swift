import AppKit
import OSLog
import VisionKit

/// The long-lived parts of the app, created once at launch and shared by the interface.
final class AppServices {
    let preferences: Preferences
    let library: Library
    let capture: CaptureController
    let activity: ActivityController
    let imageProvider: FrameImageProvider
    let semanticIndex: SemanticIndex
    /// Has what was just recorded indexed soon while search is open.
    let recentIndexing: RecentIndexing
    let searchModel: ModelStore
    let pictureModel: ModelStore
    let pictureSearch: PictureSearch
    /// Puts the results of a search in their final order once the reranking model judged them.
    let reranker: Reranker
    let rerankerModel: ModelStore
    let audio: AudioCaptureController
    let speechIndexer: SpeechIndexer
    let transcriptionModel: ModelStore
    /// Plays the recorded sound under the timeline's playhead.
    let playback: SoundPlayer
    /// The clock that the services wait on, and the interface with them.
    let clock: any Clock<Duration>
    /// Reads the text of a picture shown, so that it can be selected.
    let readPictureText: @MainActor (CGImage) async throws -> ImageAnalysis?
    /// How the interface shows its changes.
    let motion: Motion
    let permissions: PermissionMonitor
    /// Whether the displays sleep, and where the system says that they sleep and wake,
    /// for what runs only while someone can look.
    let screen: ScreenSource
    let announcements: SystemAnnouncements
    let siteIcons: SiteIcons
    /// Answers agents while they are allowed; nothing listens otherwise.
    let agents: AgentServer
    #if DEBUG
    /// What the stage has Settings read of the indexes in place of the library's own counts.
    var stageIndexingProgress: IndexingProgress?
    #endif
    let agentExclusions = AgentExclusions()
    /// Reads what the system reported of the user's devices, while the system lets it.
    let importer: BiomeImporter
    /// Which browser windows are private, which nothing records the content of.
    let privateWindows: PrivateWindows
    /// The people the user messaged or called, joined by the user's contacts.
    let people: PeopleDirectory
    /// What Settings reads and changes of the Mac.
    let settingsSystem: SettingsSystem
    /// Opens a pane of System Settings by its address.
    let openSystemSettings: (URL) -> Void
    private var waitingWork: WaitingWork?

    /// - Parameter system: The parts of the Mac that the services read, listen to and ask.
    ///   None of them is reached any other way.
    init(preferences: Preferences, library: Library, seeds: IdentifierSeeds, system: SystemSources) {
        self.preferences = preferences
        settingsSystem = system.settings
        openSystemSettings = system.openSystemSettings
        let permissions = PermissionMonitor(system: system.permissions, workspace: system.announcements.workspace)
        self.permissions = permissions
        self.library = library
        screen = system.screen
        announcements = system.announcements
        let privateWindows = system.privateWindows
        self.privateWindows = privateWindows
        // The setting holds for every source at once, from the next reading on.
        privateWindows.isOn = preferences.leavesOutPrivateWindows
        // A covered browser the user has not decided about is asked for once a process: the
        // system's request, then the browser again with the answer.
        privateWindows.onControlNotDecided { [weak privateWindows] processID in
            Task { @MainActor in
                await permissions.askToControl(processID)
                privateWindows?.controlMayHaveChanged()
            }
        }
        privateWindows.onControlChange { [weak privateWindows] in
            Task { @MainActor in
                guard let privateWindows else { return }
                NotificationCenter.default.post(name: .privateBrowsersDidChange, object: privateWindows)
            }
        }
        // The browsers' bundles are read before the first frame needs them, and an app's
        // bundle again when it launches, since it may be a browser installed or updated since.
        Task.detached(priority: .utility) { privateWindows.prepare() }
        system.announcements.workspace.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil) { notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = application.bundleIdentifier else { return }
            Task.detached(priority: .utility) { privateWindows.appDidLaunch(bundleID) }
        }
        system.announcements.workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            privateWindows.processDidEnd(application.processIdentifier)
        }
        // Whether the user lets the app control a browser is read again whenever the
        // permissions are: often while System Settings runs, where it is changed.
        permissions.whenChecked { [weak privateWindows] in
            Task.detached(priority: .utility) { privateWindows?.controlMayHaveChangedInSettings() }
        }
        siteIcons = system.siteIcons(library)
        // The permission and the user's switch for it turn the reading on or off: it goes on
        // whatever the state of the recording switch and Audio. A pause in recording changes
        // what it keeps of this Mac, so it reads again once the log holds the pause.
        let permissionStates = permissions.states
        let activitySources = system.activity()
        let counterparts = activitySources.counterparts
        let importer = BiomeImporter(
            library: library, store: system.biomeStore, isOn: { permissionStates.isGranted(.fullDiskAccess) },
            turnedOff: preferences.turnedOffSources, excludedApps: { ExcludedApps(await preferences.excludedBundleIDs, counterparts: counterparts) },
            cutoff: { await preferences.retentionPeriod.cutoff() }, now: { Date() },
            onRowsWritten: { Task { @MainActor in await Self.askForContacts(permissions: permissions, library: library) } }
        )
        self.importer = importer
        people = PeopleDirectory(library: library, contacts: system.contacts, mayReadContacts: { permissionStates.isGranted(.contacts) })
        let soundStatus = SoundCaptureStatusBox()
        let captureState = CaptureStateBox()
        let activity = ActivityController(
            library: library, preferences: preferences, permissions: permissions, sources: activitySources,
            displaysAreAsleep: system.screen.areDisplaysAsleep, announcements: system.announcements, clock: system.clock,
            soundStatus: soundStatus, captureState: captureState, importer: importer
        )
        self.activity = activity
        let speechIndexer = SpeechIndexer(library: library, clock: system.clock)
        self.speechIndexer = speechIndexer
        let audio = AudioCaptureController(
            library: library, preferences: preferences, permissions: permissions, sources: system.sound, clock: system.clock,
            counterparts: counterparts, status: soundStatus,
            onSoundWritten: { speechIndexer.readRecordedSound($0) }, onStatusChange: { activity.soundStatusDidChange() }
        )
        self.audio = audio
        playback = SoundPlayer(
            source: LibrarySound(library: library, excludedBundleIDs: { await preferences.excludedBundleIDs }),
            output: system.sound.makeSoundOutput(), clock: system.clock
        )
        clock = system.clock
        readPictureText = system.readPictureText
        motion = system.motion
        NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: permissions, queue: .main) { _ in
            importer.readSoon()
        }
        imageProvider = FrameImageProvider(location: library.location, clock: system.clock)
        let pictureSearch = PictureSearch(library: library)
        self.pictureSearch = pictureSearch
        let capture = CaptureController(
            library: library, seeds: seeds, preferences: preferences, permissions: permissions, screen: system.screen,
            announcements: system.announcements, clock: system.clock, textReader: system.textReader,
            stateBox: captureState, counterparts: counterparts, onStateChange: { activity.captureStateDidChange() }
        ) {
            activity.frontWindow(at: $0)
        }
        self.capture = capture
        var excludedBundleIDs = preferences.excludedBundleIDs
        var retention = preferences.retentionPeriod
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak capture, weak activity, weak audio, playback] _ in
            MainActor.assumeIsolated {
                // Close the sample gates before the log timestamps the change. Looking
                // up bundles, checking browsers and stopping devices can all block.
                audio?.retireInputsIfNeeded()
                let round = capture?.retireRound()
                activity?.applyPreferences()
                if let round { capture?.restart(after: .zero, in: round) }
                if privateWindows.isOn != preferences.leavesOutPrivateWindows { privateWindows.isOn = preferences.leavesOutPrivateWindows }
                audio?.synchronize()
                if preferences.retentionPeriod != retention {
                    retention = preferences.retentionPeriod
                    importer.readSoon()
                }
                guard preferences.excludedBundleIDs != excludedBundleIDs else { return }
                excludedBundleIDs = preferences.excludedBundleIDs
                // Already buffered playback can include the app just excluded.
                playback.send(.sourceDidChange)
            }
        }
        let semanticIndex = SemanticIndex(library: library)
        self.semanticIndex = semanticIndex
        recentIndexing = RecentIndexing(capture: capture, library: library, semanticIndex: semanticIndex)
        // Each model is used from the moment its files are in the library's folder, and
        // no longer once they are deleted. What is stored from a model is kept under its
        // provenance, so new files or new code make it again.
        let logger = Logger(subsystem: "Models", category: "AppServices")
        let embeddingModel = EmbeddingModel.standard
        searchModel = ModelStore(
            package: embeddingModel.package, location: library.location, conditions: system.modelDownloads, preferences: preferences,
            onInstalled: { directory in
                do {
                    let provenance = try await embeddingModel.provenance(in: directory)
                    await semanticIndex.setModel(embeddingModel, installed: (directory, provenance))
                    Task(priority: .background) { await semanticIndex.indexRecent() }
                } catch {
                    logger.error("Could not read the files of the embedding model: \(error.localizedDescription)")
                }
            },
            onDeleted: { await semanticIndex.setModel(embeddingModel, installed: nil) }
        )
        let pictures = PictureModel.standard
        pictureModel = ModelStore(
            package: pictures.package, location: library.location, conditions: system.modelDownloads, preferences: preferences,
            onInstalled: { directory in
                // Nothing uses the old models while the pictures stored from other files or by
                // other code go.
                await pictureSearch.setEncoder(nil)
                await capture.setPictureEncoder(nil)
                do {
                    try await library.preparePictures(for: try await pictures.provenance(in: directory), ranges: pictures.vectorRanges)
                } catch {
                    logger.error("Could not prepare the pictures for the installed picture models: \(error.localizedDescription)")
                    return
                }
                await pictureSearch.setEncoder(PictureQueryEncoder(model: pictures, directory: directory))
                await capture.setPictureEncoder(PictureEncoder(model: pictures, directory: directory))
            },
            onDeleted: {
                await pictureSearch.setEncoder(nil)
                await capture.setPictureEncoder(nil)
            }
        )
        let reranker = Reranker(model: .standard)
        self.reranker = reranker
        rerankerModel = ModelStore(
            package: RerankerModel.standard.package, location: library.location, conditions: system.modelDownloads, preferences: preferences,
            onInstalled: { await reranker.setModel(directory: $0) },
            onDeleted: { await reranker.setModel(directory: nil) }
        )
        agents = AgentServer(protocolHandler: AgentProtocol(tools: AgentTools(
            library: library, people: people, semanticIndex: semanticIndex, pictureSearch: pictureSearch, reranker: reranker, imageProvider: imageProvider,
            exclusions: agentExclusions
        )), path: system.agentSocketPath)
        transcriptionModel = ModelStore(
            package: TranscriptionModel.package, location: library.location, conditions: system.modelDownloads, preferences: preferences,
            onInstalled: { directory in
                do {
                    let provenance = try await TranscriptionModel.provenance(in: directory)
                    try await library.prepareSpeech(for: provenance)
                    speechIndexer.setModel((directory, provenance))
                } catch {
                    logger.error("Could not prepare the speech for the installed transcription model: \(error.localizedDescription)")
                }
            },
            onDeleted: { speechIndexer.setModel(nil) }
        )
    }

    /// What is recorded now, by every recorder. It changes with the preferences and is
    /// announced by `captureStateDidChange`, `soundStatusDidChange` and `activityLogDidChange`.
    var recording: RecordingState {
        RecordingState(isRecordingEnabled: preferences.isRecordingEnabled, screen: capture.state, sound: audio.status.current, isLogging: activity.isLogging)
    }

    /// Shows the system's request for the user's contacts once the library holds someone the
    /// user messaged or called and the user has not decided, as the request for the
    /// microphone comes once sound is to be recorded: the contacts are of use only to show people.
    func askForContactsOnceThereArePeople() async {
        await Self.askForContacts(permissions: permissions, library: library)
    }

    private static func askForContacts(permissions: PermissionMonitor, library: Library) async {
        guard permissions.state(of: .contacts) == .notDecided, (try? await library.hasPersonHandles()) == true else { return }
        await permissions.ask(.contacts)
    }

    /// Downloads the models that are missing and that the user did not stop or delete, one
    /// at a time: the search model first, since search depends on it most, then the picture
    /// model, the ranking model and the transcription model.
    func downloadModels() {
        let stores = [searchModel, pictureModel, rerankerModel, transcriptionModel]
        Task {
            for store in stores { await store.downloadAutomatically() }
        }
    }

    /// Has the work that waits in the library done, at times the system chooses, for as long
    /// as the app runs. Text comes first and its meaning next, since most searches are for
    /// text; then the pictures, then the sounds.
    func scheduleWaitingWork() {
        guard waitingWork == nil else { return }
        let capture = capture
        let semanticIndex = semanticIndex
        let speechIndexer = speechIndexer
        waitingWork = WaitingWork([
            { shouldDefer in await capture.readWaitingFrames(shouldDefer: shouldDefer) },
            { shouldDefer in await semanticIndex.indexWaiting(shouldDefer: shouldDefer) },
            { shouldDefer in await capture.lookAtWaitingFrames(shouldDefer: shouldDefer) },
            { shouldDefer in await speechIndexer.readWaitingSounds(shouldDefer: shouldDefer) },
        ])
    }
}
