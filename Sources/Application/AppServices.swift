import AppKit
import OSLog
import VisionKit

/// The long-lived parts of the app, created once at launch and shared by the interface.
final class AppServices {
    let preferences: Preferences
    let library: Library
    private let deletions = OrderedTasks(priority: .background)
    private var retentionTask: Task<Void, Never>?
    private var requestedCutoff: Date?
    private var deletingAll: Task<RecordingsDeletion, Never>?
    private var isQuitting = false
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
    var stageMissingModels = Set<SearchReadiness.Kind>()
    #endif
    /// Reads what the system reported of the user's devices, while the system lets it.
    let importer: BiomeImporter
    /// The people the user messaged or called, joined by the user's contacts.
    let people: PeopleDirectory
    /// What Settings reads and changes of the Mac.
    let settingsSystem: SettingsSystem
    /// Opens a pane of System Settings by its address.
    let openSystemSettings: (URL) -> Void
    private var waitingWork: WaitingWork?

    /// - Parameter system: The parts of the Mac that the services read, listen to and ask.
    ///   None of them is reached any other way.
    init(preferences: Preferences, library: Library, seeds: IdentifierSeeds, system: SystemSources) async {
        self.preferences = preferences
        settingsSystem = system.settings
        openSystemSettings = system.openSystemSettings
        let permissions = await PermissionMonitor(system: system.permissions, workspace: system.announcements.workspace, clock: system.clock)
        self.permissions = permissions
        self.library = library
        screen = system.screen
        announcements = system.announcements
        siteIcons = system.siteIcons(library)
        // The permission and the user's switch for it turn the reading on or off: it goes on
        // whatever the state of the recording switch and Audio. A pause in recording changes
        // what it keeps of every device, so it reads again once the log holds the pause.
        let permissionStates = permissions.states
        let activitySources = system.activity()
        let counterparts = activitySources.counterparts
        people = PeopleDirectory(library: library, contacts: system.contacts, mayReadContacts: { permissionStates.isGranted(.contacts) })
        let captureState = CaptureStateBox()
        let activity = ActivityController(
            library: library, preferences: preferences, permissions: permissions, sources: activitySources,
            displaysAreAsleep: system.screen.areDisplaysAsleep, announcements: system.announcements, clock: system.clock,
            captureState: captureState
        ) { recorder in
            BiomeImporter(
                library: library, recorder: recorder, store: system.biomeStore, isOn: { permissionStates.isGranted(.fullDiskAccess) },
                turnedOff: preferences.turnedOffSources,
                cutoff: { await preferences.retentionPeriod.cutoff() }, now: { Date() },
                onRowsWritten: { Task { @MainActor in await Self.askForContacts(permissions: permissions, library: library) } }
            )
        }
        let importer = activity.importer
        self.importer = importer
        self.activity = activity
        // The transcription of the microphones waits for what the recorder has settled of what was played.
        let settledSound = SettledSound()
        let speechIndexer = SpeechIndexer(library: library, clock: system.clock, settled: settledSound)
        self.speechIndexer = speechIndexer
        let audio = AudioCaptureController(
            library: library, preferences: preferences, permissions: permissions, sources: system.sound, clock: system.clock,
            counterparts: counterparts, settled: settledSound,
            onSoundWritten: { speechIndexer.readRecordedSound($0) }, onStatusChange: { activity.soundStatusDidChange(to: $0) }
        )
        self.audio = audio
        let playbackCanceller = LoadedEchoCanceller(clock: system.clock)
        let player = SoundPlayer(
            source: LibrarySound(
                library: library, excludedBundleIDs: { await preferences.excludedBundleIDs }, canceller: { await playbackCanceller.canceller() }
            ),
            output: system.sound.makeSoundOutput(), clock: system.clock, onPlayed: { audio.record($0) }
        )
        playback = player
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
                // up bundles and stopping devices can block.
                if let capture, !capture.isSuspended {
                    audio?.retireInputsIfNeeded()
                    let round = capture.retireRound()
                    activity?.applyPreferences()
                    capture.restart(after: .zero, in: round)
                    audio?.synchronize()
                }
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
        // A ModelStore can announce an installed model as soon as it is created. Finish
        // the previous deletion first, while nothing can replace the store being checked.
        do {
            try await semanticIndex.finishRemovalIfNeeded()
        } catch {
            let failure = error as NSError
            let code = ((error as? SQLiteError)?.code ?? (error as? VectorStore.Failure)?.code).map(Int.init) ?? failure.code
            Logger(subsystem: "Library", category: "Deletion").error(
                "Could not remove obsolete entry vectors (\(failure.domain, privacy: .public) \(code)): \(String(describing: error))"
            )
        }
        self.semanticIndex = semanticIndex
        recentIndexing = RecentIndexing(capture: capture, speech: speechIndexer, library: library, semanticIndex: semanticIndex, clock: system.clock)
        // Each model is used from the moment its files are in the library's folder, and
        // no longer once they are deleted. What is stored from a model is kept under its
        // provenance, so new files or new code make it again.
        let logger = Logger(subsystem: "Models", category: "AppServices")
        let embeddingModel = EmbeddingModel.standard
        // Later changes of model also replace the store only between deletions.
        let deletions = self.deletions
        searchModel = ModelStore(
            package: embeddingModel.package, location: library.location, conditions: system.modelDownloads, preferences: preferences,
            onInstalled: { directory in
                do {
                    let provenance = try await embeddingModel.provenance(in: directory)
                    await deletions.add { await semanticIndex.setModel(embeddingModel, installed: (directory, provenance)) }.value
                    await Task(priority: .background) { await semanticIndex.indexRecent() }.value
                } catch {
                    logger.error("Could not read the files of the embedding model: \(error.localizedDescription)")
                }
            },
            onDeleted: { await deletions.add { await semanticIndex.setModel(embeddingModel, installed: nil) }.value }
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
                await capture.setPictureEncoder(PictureEncoder(model: pictures, directory: directory, loader: .coreML))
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
            exclusions: preferences.agentExclusions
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
                await playbackCanceller.setDirectory(directory)
                player.send(.sourceDidChange)
            },
            onDeleted: {
                speechIndexer.setModel(nil)
                await playbackCanceller.setDirectory(nil)
                player.send(.sourceDidChange)
            }
        )
    }

    /// What is recorded now, by every recorder. It changes with the preferences and is
    /// announced by `captureStateDidChange`, `soundStatusDidChange` and `activityLogDidChange`.
    var recording: RecordingState {
        let log = activity.logStatus
        return RecordingState(isRecordingEnabled: preferences.isRecordingEnabled, screen: capture.state, sound: audio.status, isLogging: log.isLogging, displaysAreAsleep: log.displaysAreAsleep)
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

    func startRetention() {
        preferences.retentionDidChange = { [weak self] cutoff in
            self?.requestRetention(before: cutoff)
        }
        applyRetention()
    }

    @discardableResult
    func applyRetention() -> Task<Void, Never> {
        if let retentionTask, requestedCutoff != nil { return retentionTask }
        return requestRetention(before: preferences.retentionPeriod.cutoff())
    }

    /// Changes while a pass runs replace the next cutoff. The whole pass, including
    /// the index write, runs in the same order as manual deletions.
    @discardableResult
    private func requestRetention(before cutoff: Date?) -> Task<Void, Never> {
        guard !isQuitting else { return Task {} }
        requestedCutoff = cutoff
        if let retentionTask { return retentionTask }
        guard cutoff != nil else { return Task {} }
        let task = deletions.add { await self.purgeOldRecordings() }
        retentionTask = task
        return task
    }

    private func purgeOldRecordings() async {
        defer { retentionTask = nil }
        while !isQuitting, let cutoff = requestedCutoff {
            requestedCutoff = nil
            var deletion = await library.purge(before: cutoff)
            if deletion.deleted.sounds > 0 { await speechIndexer.discardDeletedSounds() }
            await finishEntryRemoval(&deletion)
            announce(deletion)
        }
    }

    func deleteRecordings(ofApps apps: Set<String>) async -> RecordingsDeletion {
        await deletions.add {
            await self.deleteAppRecordings(apps)
        }.value
    }

    private func deleteAppRecordings(_ apps: Set<String>) async -> RecordingsDeletion {
        guard !isQuitting else { return .failed(CancellationError()) }
        await capture.sealForViewing()
        await audio.settle()
        var deletion = await library.deleteRecordings(ofApps: apps)
        await finishEntryRemoval(&deletion)
        announce(deletion)
        return deletion
    }

    /// Stop accepting samples before yielding to a previous deletion, a permission
    /// callback or a display change. A second request shares the operation in flight.
    func deleteAllRecordings(retrying previous: RecordingsDeletion? = nil) async -> RecordingsDeletion {
        guard !isQuitting else { return .failed(CancellationError()) }
        if let deletingAll { return await deletingAll.value }
        if let previous, previous.commit == .complete {
            return await deletions.add { await self.retryCleanup(after: previous) }.value
        }
        suspendRecording()
        let task = deletions.add { await self.deleteAll() }
        deletingAll = task
        return await task.value
    }

    private func suspendRecording() {
        capture.isSuspended = true
        audio.isSuspended = true
        importer.configure(turnedOff: [.reportedActivity])
    }

    private func deleteAll() async -> RecordingsDeletion {
        defer {
            deletingAll = nil
            if !isQuitting {
                capture.isSuspended = false
                audio.isSuspended = false
                activity.start()
                capture.restart(after: .zero)
                audio.synchronize()
            }
        }
        guard !isQuitting else { return .failed(CancellationError()) }
        await capture.shutDown()
        await audio.stop()
        await activity.shutDown()
        var result = await library.deleteAll()
        if result.commit == .complete {
            await activity.discardDeleted()
            await speechIndexer.discardDeletedSounds()
        }
        await finishEntryRemoval(&result)
        announce(result)
        return result
    }

    private func retryCleanup(after previous: RecordingsDeletion) async -> RecordingsDeletion {
        var result = await library.finishDeletingRecordings(deleted: previous.deleted)
        await finishEntryRemoval(&result)
        announce(result, cleanupOnly: true)
        return result
    }

    private func finishEntryRemoval(_ result: inout RecordingsDeletion) async {
        guard result.commit != .none else { return }
        do {
            try await semanticIndex.finishRemovalIfNeeded()
        } catch {
            result.problems.append(.entryVectorsNotRemoved(error: error))
        }
    }

    /// Quitting suppresses restarts immediately and waits for an active commit
    /// before the library releases its lock.
    func beginTermination() {
        isQuitting = true
        agents.stop()
        importer.beginTermination()
        requestedCutoff = nil
        suspendRecording()
    }

    /// Also used when the app quits as these services are being created.
    /// Installed models can start preparing the library during initialization.
    ///
    /// The recording comes first: its movies and sounds are finished and all of it is
    /// committed before anything waits for a deletion, whose work can take longer than
    /// quitting may. What a deletion has committed then is cleaned up when the library is next
    /// opened; recordings of an app that it had not reached stay.
    func finishTermination() async {
        await capture.endCapture()
        await audio.stop()
        await activity.shutDown()
        // `close` commits again, and tells of a failure as little.
        try? await library.commit()
        await finishDeletions()
        await capture.finishFrameInWork()
        await importer.finishTermination()
        await pictureModel.finishChanges()
        await transcriptionModel.finishChanges()
        await rerankerModel.finishChanges()
        try? await library.close()
    }

    func finishDeletions() async {
        await searchModel.finishChanges()
        await deletions.add {}.value
    }

    private func announce(_ result: RecordingsDeletion, cleanupOnly: Bool = false) {
        let logger = Logger(subsystem: "Library", category: "Deletion")
        for problem in result.problems {
            logger.error("Could not finish deleting recordings: \(String(describing: problem))")
        }
        if !cleanupOnly, result.deleted != .zero {
            NotificationCenter.default.post(name: .libraryDidDeleteRecordings, object: library)
        }
        NotificationCenter.default.post(name: .libraryDidFinishCleanup, object: library)
    }
}
