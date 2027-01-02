import AppKit
import OSLog
import VisionKit

/// The long-lived parts of the app, created once at launch and shared by the interface.
final class AppServices {
    let preferences: Preferences
    let library: Library
    let spelling: SearchSpelling
    /// Runs the deletions of recordings, one after another.
    private let deletions = OrderedTasks(priority: .background)
    /// The pass of retention under way or waiting, the date before which it deletes, and
    /// whether it is to run (again).
    private var retention: (task: Task<Void, Never>, cutoff: Date?, isDue: Bool)?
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
    private let settledSound: SettledSound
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
        spelling = system.spelling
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
        settledSound = SettledSound()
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
            announcements: system.announcements, clock: system.clock, encoders: system.videoEncoders, textReader: system.textReader,
            stateBox: captureState, counterparts: counterparts, onStateChange: { activity.captureStateDidChange() }
        ) {
            activity.frontWindow(on: $1, at: $0)
        }
        self.capture = capture
        var excludedBundleIDs = preferences.excludedBundleIDs
        var retention = preferences.retentionPeriod
        /// Takes the preferences in, or the excluded apps again when an app's counterparts changed.
        let apply = { @MainActor [weak capture, weak activity, weak audio] (counterpartsChanged: Bool) in
            // Close the sample gates before the log timestamps the change. Looking
            // up bundles and stopping devices can block.
            guard let capture, !capture.isSuspended else { return }
            audio?.retireInputsIfNeeded(counterpartsChanged: counterpartsChanged)
            let round = capture.retireRound()
            activity?.applyPreferences(counterpartsChanged: counterpartsChanged)
            capture.restart(after: .zero, in: round)
            audio?.synchronize()
        }
        NotificationCenter.default.addObserver(forName: AppCounterparts.didChangeNotification, object: AppCounterparts.shared, queue: .main) { [playback] _ in
            MainActor.assumeIsolated {
                apply(true)
                // Buffered playback can include the app under the identifier just learned.
                playback.send(.sourceDidChange)
            }
        }
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [playback] _ in
            MainActor.assumeIsolated {
                apply(false)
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
                // Nothing uses the old models while the pictures of another encoder go, or the frames
                // that another finder looked at are marked.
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
            onDeleted: { await reranker.setModel(directory: nil) },
            beforeDeleting: { reranker.forgetSpecialized(in: $0) }
        )
        agents = AgentServer(protocolHandler: AgentProtocol(tools: AgentTools(
            library: library, spelling: system.spelling, people: people, semanticIndex: semanticIndex, pictureSearch: pictureSearch, reranker: reranker, imageProvider: imageProvider,
            exclusions: preferences.agentExclusions, finishPictures: { await capture.sealForViewing(through: $0) }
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
        NotificationCenter.default.addObserver(forName: AppCounterparts.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.runDeletionsOfAppsIdentified() }
        }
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
        capture.readFramesLeftBefore()
        waitingWork = WaitingWork([
            { shouldDefer in await capture.readWaitingFrames(shouldDefer: shouldDefer) },
            { shouldDefer in await semanticIndex.indexWaiting(shouldDefer: shouldDefer) },
            { shouldDefer in await capture.lookAtWaitingFrames(shouldDefer: shouldDefer) },
            { shouldDefer in await speechIndexer.readWaitingSounds(shouldDefer: shouldDefer) },
        ])
    }

    func startRetention() -> Task<Void, Never> {
        preferences.retentionDidChange = { [weak self] cutoff in
            self?.requestRetention(before: cutoff)
        }
        return applyRetention()
    }

    @discardableResult
    func applyRetention() -> Task<Void, Never> {
        requestRetention(before: preferences.retentionCutoff())
    }

    /// A pass of retention also runs the requests of the user's that are not done. Asked for
    /// while one runs, the pass runs once more with the latest date, unless the app quits.
    @discardableResult
    private func requestRetention(before cutoff: Date?) -> Task<Void, Never> {
        guard !isQuitting else { return Task {} }
        if let retention {
            self.retention = (retention.task, cutoff, true)
            return retention.task
        }
        let task = deletions.add { @MainActor in
            while let due = self.retention, due.isDue, !self.isQuitting {
                self.retention = (due.task, due.cutoff, false)
                let pass = await self.runDeletions(before: due.cutoff)
                // The day that the user confirmed has had its pass once its rows are gone. A
                // pass that quitting stopped has not; what the clean-up after the rows left goes
                // with the next pass, whatever its day.
                if let cutoff = due.cutoff, pass?.reachedCutoff == true, !self.isQuitting { self.preferences.retentionCutoffWasApplied(cutoff) }
            }
            self.retention = nil
        }
        retention = (task, cutoff, true)
        return task
    }

    /// The apps whose recordings are being deleted, by the identifiers the user chose them by,
    /// in lower case. Settings shows them so until all of it is gone.
    private(set) var appsBeingDeleted: Set<String> = []

    private func readAppsBeingDeleted() async {
        do { setAppsBeingDeleted(try await library.appsBeingDeleted()) } catch {
            Logger(subsystem: "Library", category: "Deletion").error("Could not read the apps being deleted: \(String(describing: error))")
        }
    }

    /// Notes which apps' recordings are being deleted, and says so when it changed. The stage
    /// sets them too.
    func setAppsBeingDeleted(_ apps: Set<String>) {
        let apps = apps.appIdentifiers
        guard apps != appsBeingDeleted else { return }
        appsBeingDeleted = apps
        NotificationCenter.default.post(name: .appsBeingDeletedDidChange, object: self)
    }

    /// Hands in a request to delete what was recorded of the apps until `moment`, when the user
    /// confirmed it, and waits until it has run. With `takesUnnamedFiles`, the recordings that
    /// nothing tells the apps of go too.
    func deleteRecordings(ofApps apps: Set<String>, at moment: Date = Date(), takingUnnamedFiles takesUnnamedFiles: Bool = false) async -> RecordingsDeletion {
        await request { try await $0.requestDeletion(ofApps: apps, at: moment, takingUnnamedFiles: takesUnnamedFiles) }
    }

    /// Hands in a request to delete all that was recorded from `start` up to `end`, when the
    /// user confirmed it, and waits until it has run. Recording goes on.
    func deleteRecordings(from start: Date, to end: Date) async -> RecordingsDeletion {
        await request { try await $0.requestDeletion(from: start, to: end) }
    }

    /// Hands in a request to delete all that was recorded until `moment`, when the user
    /// confirmed it, and waits until it has run. Recording stops while their records are cleared.
    func deleteAllRecordings(at moment: Date = Date()) async -> RecordingsDeletion {
        await request { try await $0.requestDeletion(ofApps: nil, at: moment) }
    }

    /// Try Again: runs every request that is not done, and tells its problems again.
    func retryDeletions() async {
        guard !isQuitting else { return }
        do { try await library.retryDeletions() } catch {
            Logger(subsystem: "Library", category: "Deletion").error("Could not try the deletions again: \(String(describing: error))")
        }
        // When the requests cannot be read, no pass ran them: the alert says so again.
        if await deletions.add({ await self.runDeletions(before: nil) }).value == nil {
            await library.keepUnstoredProblems([.recordsNotDeleted], ofRequest: Library.unreadRequests)
        }
    }

    /// Runs the requests that waited until macOS said under which other identifiers their apps
    /// are known.
    func runDeletionsOfAppsIdentified() async {
        guard !isQuitting, let pending = try? await library.pendingDeletions(), pending.contains(where: { $0.apps != nil && !$0.rowsGone }) else { return }
        _ = await deletions.add { await self.runDeletions(before: nil) }.value
    }

    /// - Parameter store: Stores the request and returns its number, `nil` when there is nothing to delete.
    private func request(_ store: (Library) async throws -> Int64?) async -> RecordingsDeletion {
        guard !isQuitting else { return RecordingsDeletion(problem: .notDeleted) }
        let id: Int64
        do {
            guard let stored = try await store(library) else { return RecordingsDeletion() }
            id = stored
        } catch {
            Logger(subsystem: "Library", category: "Deletion").error("Could not store a request to delete recordings: \(String(describing: error))")
            return RecordingsDeletion(problem: .notDeleted)
        }
        await readAppsBeingDeleted()
        let pass = await deletions.add { await self.runDeletions(before: nil) }.value
        // No pass ran it when the requests could not be read: that is told with the problems
        // of the requests.
        guard let pass else {
            await library.keepUnstoredProblems([.recordsNotDeleted], ofRequest: id)
            return RecordingsDeletion()
        }
        // Its problems are kept with it, and told from there. A request that is not in the
        // batch was done by an earlier pass.
        return RecordingsDeletion(deleted: pass.requests[id]?.deleted ?? .zero)
    }

    /// Runs one batch: the requests stored when it begins, then with a cutoff the old
    /// recordings. A request stored meanwhile waits for the next batch. The recorders are
    /// readied for the batch first: stopped while the records of all recordings are cleared,
    /// and started again as soon as that is done; what they hold is committed before the
    /// records of apps and of stretches go.
    /// - Returns: What the pass did, `nil` when none ran.
    private func runDeletions(before cutoff: Date?) async -> Library.DeletionPass? {
        guard !isQuitting else { return nil }
        let batch: [Library.DeletionRequest]
        do { batch = try await library.pendingDeletions() } catch {
            Logger(subsystem: "Library", category: "Deletion").error("Could not read the requests to delete recordings: \(String(describing: error))")
            return nil
        }
        await readAppsBeingDeleted()
        // A sound of an earlier run that is still open holds the states of all later time.
        await SoundRecorder.endSoundsLeftUnended(in: library)
        let clears = batch.contains { $0.clears && !$0.rowsGone }
        if clears {
            suspendRecording()
            await capture.shutDown()
            await audio.stop()
            await activity.shutDown()
        }
        var isLogSaved = true
        if batch.contains(where: { !$0.clears && !$0.rowsGone }) {
            await capture.sealForViewing()
            // Sound that is being recorded has no part in a stretch that ended before it began.
            if await holdsLiveSound(batch) { await audio.settle() }
            // After a failed commit the activity log writes again what it holds, which could
            // bring back records of the apps after their deletion.
            isLogSaved = await activity.save()
        }
        let semanticIndex = semanticIndex
        let pass = await library.runDeletions(
            batch, before: cutoff, mayDeleteRecordsOfApps: isLogSaved,
            afterClearing: { @MainActor in await self.resumeRecording() },
            removeEntryVectors: { try await semanticIndex.finishRemovalIfNeeded() }
        )
        if pass.deleted.sounds > 0 { await speechIndexer.discardDeletedSounds() }
        if pass.deleted != .zero {
            NotificationCenter.default.post(name: .libraryDidDeleteRecordings, object: library)
        }
        await readAppsBeingDeleted()
        NotificationCenter.default.post(name: .libraryDidFinishCleanup, object: library)
        return pass
    }

    /// Whether a request can take sound of a file being written, or not yet written. What was
    /// heard can wait long for its file, so the recorder's own word counts, not the clock.
    private func holdsLiveSound(_ requests: [Library.DeletionRequest]) async -> Bool {
        let settled = settledSound.current
        guard let open = try? await library.unendedSounds() else { return true }
        return Self.holdsLiveSound(requests, settledBefore: settled, filesBegunAt: open.map(\.startDate))
    }

    nonisolated static func holdsLiveSound(_ requests: [Library.DeletionRequest], settledBefore settled: Date, filesBegunAt begun: [Date]) -> Bool {
        let waiting = requests.filter { !$0.rowsGone }
        guard let last = waiting.map(\.moment).max(), waiting.allSatisfy({ $0.start != nil }), last < settled else { return true }
        return begun.contains { $0 < last }
    }

    private func suspendRecording() {
        capture.isSuspended = true
        audio.isSuspended = true
        importer.configure(turnedOff: [.reportedActivity])
    }

    /// Starts the recorders again after the records of all recordings were cleared, which
    /// forget what they knew of them.
    private func resumeRecording() async {
        await activity.discardDeleted()
        await speechIndexer.discardDeletedSounds()
        guard !isQuitting else { return }
        capture.isSuspended = false
        audio.isSuspended = false
        activity.start()
        capture.restart(after: .zero)
        audio.synchronize()
    }

    /// Quitting suppresses restarts immediately and waits for an active commit
    /// before the library releases its lock.
    func beginTermination() {
        isQuitting = true
        agents.stop()
        importer.beginTermination()
        suspendRecording()
    }

    /// Also used when the app quits as these services are being created.
    /// Installed models can start preparing the library during initialization.
    ///
    /// The recording comes first: its movies and sounds are finished and all of it is
    /// committed before anything waits for a deletion, whose work can take longer than
    /// quitting may. A deletion ends after the turn under way; the next opening goes on with it.
    func finishTermination() async {
        await capture.endCapture()
        await audio.stop()
        await activity.shutDown()
        // `close` commits again, and tells of a failure as little.
        try? await library.commit()
        await library.endDeletions()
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
}
