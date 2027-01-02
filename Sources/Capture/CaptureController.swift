import AppKit
import OSLog

extension Notification.Name {
    static let captureStateDidChange = Notification.Name("CaptureController.stateDidChange")
    /// Capture began taking images anew, after a change of the displays or of what is
    /// recorded, also when it was taking them before: the live sources given until then
    /// have ended.
    static let captureDidRestart = Notification.Name("CaptureController.didRestart")
    /// Posted after recordings were deleted: those older than the retention period, or all.
    static let libraryDidFinishCleanup = Notification.Name("Library.didFinishCleanup")
    /// Posted when the apps whose recordings are being deleted changed (`AppServices.appsBeingDeleted`).
    static let appsBeingDeletedDidChange = Notification.Name("AppServices.appsBeingDeletedDidChange")
    static let libraryDidDeleteRecordings = Notification.Name("Library.didDeleteRecordings")
}

/// Starts and stops screen capture in response to the user, preferences, and the system.
final class CaptureController {
    nonisolated enum State: Equatable, Sendable {
        case paused
        /// Recording is on, but the user turned the screen off: no picture is taken while the
        /// rest records.
        case turnedOff
        case capturing
        /// No permission decision has arrived yet. The user has nothing to respond to.
        case checkingPermission
        /// Capture is wanted but macOS has not granted screen recording access.
        case needsPermission
        /// Capture is wanted and allowed, but it could not start. It is tried again.
        case couldNotStart
        /// Images are taken, but they cannot be stored, for the reason given if one is known.
        /// Capture goes back to `capturing` as soon as one is stored.
        case couldNotSave(StorageFailure?)
        /// Capture is wanted, but the displays are asleep and show nothing. It starts again
        /// when they wake.
        case displaysAsleep

        /// Whether capture is wanted and allowed and fails.
        var isFailed: Bool {
            switch self {
            case .couldNotStart, .couldNotSave: true
            default: false
            }
        }
    }

    private(set) var state: State = .paused {
        didSet {
            guard state != oldValue else { return }
            stateBox.set(state)
            onStateChange()
            NotificationCenter.default.post(name: .captureStateDidChange, object: self)
        }
    }

    private let stateBox: CaptureStateBox
    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let screen: ScreenSource
    private let counterparts: @Sendable (String) -> [String]?
    private let onStateChange: () -> Void
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    private let pipeline: CapturePipeline
    private let indexer: TextIndexer
    /// Absent while the picture models are not installed.
    private var pictureIndexer: PictureIndexer?
    /// The time the frames are raised from, while they are.
    private var raisedSince: Date?
    private let library: Library
    private var recorder: ScreenRecorder!
    private(set) var restartTask: Task<Void, Never>?
    /// The end of capture under way.
    private var ending: Task<Void, Never>?
    /// What the waits before a restart are measured on.
    private let clock: any Clock<Duration>
    /// Whether images of the screen are being taken, whatever becomes of them.
    private var isTakingImages = false
    /// How long after capture could not start it is tried again.
    private static let retryDelay: Duration = .seconds(30)
    private let logger = Logger(subsystem: "Capture", category: "CaptureController")

    /// - Parameters:
    ///   - permissions: Asked whether the screen may be recorded, and to ask the user.
    ///   - screen: The displays that images are taken of.
    ///   - announcements: Where the system says that the displays changed, slept or woke.
    ///   - encoders: Encode the movies of the frames.
    ///   - textReader: Reads the text of the frames.
    ///   - stateBox: Where the state is kept for the activity log to read.
    ///   - onStateChange: Called when the state changed, after `stateBox` has it.
    ///   - frontWindow: Reports the window in front on a display at the time a frame was taken.
    init(
        library: Library, seeds: IdentifierSeeds, preferences: Preferences, permissions: PermissionMonitor, screen: ScreenSource,
        announcements: SystemAnnouncements, clock: any Clock<Duration>, encoders: VideoEncoders = .shared, textReader: any TextReader, stateBox: CaptureStateBox,
        counterparts: @escaping @Sendable (String) -> [String]?, onStateChange: @escaping () -> Void,
        frontWindow: @escaping @Sendable (Date, CGDirectDisplayID) -> Task<FrontWindow.Observation, Never>
    ) {
        self.counterparts = counterparts
        self.stateBox = stateBox
        self.preferences = preferences
        self.permissions = permissions
        self.screen = screen
        self.onStateChange = onStateChange
        self.library = library
        self.clock = clock
        indexer = TextIndexer(library: library, clock: clock, reader: textReader)
        pipeline = CapturePipeline(
            library: library, indexer: indexer, seeds: seeds, clock: clock,
            encoders: encoders, chunkWasSealed: { [indexer] in indexer.chunkWasSealed(startingAt: $0) }, frontWindow: frontWindow
        )
        pipeline.observeStorage { [weak self] in
            Task { @MainActor in self?.storageDidChange() }
        }
        recorder = ScreenRecorder(
            clock: clock, displays: screen.displays,
            onTurn: { [pipeline] in pipeline.sealOverdue() },
            sink: { [pipeline] in pipeline.submit($0) },
            onInterruption: { [weak self] round in
                Task { @MainActor in
                    guard let self, self.recorder.isCurrent(round) else { return }
                    self.restart(after: .seconds(2))
                }
            }
        )
        observe(announcements.application, NSApplication.didChangeScreenParametersNotification) { $0.restart(after: .seconds(1)) }
        // Capture starts once the permission is given, and stops when it is taken away.
        observe(.default, .permissionsDidChange, of: permissions) { $0.permissionsDidChange() }
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            observe(announcements.workspace, name) { $0.restart(after: .seconds(1)) }
        }
    }

    isolated deinit {
        restartTask?.cancel()
        for observer in observers { observer.center.removeObserver(observer.token) }
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name, of object: AnyObject? = nil, action: @escaping @MainActor @Sendable (CaptureController) -> Void
    ) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self)
            }
        }
        observers.append((center, token))
    }

    /// Has the frames of the last day that an earlier run of the app left read, as those of a
    /// chunk sealed just now: they should not wait for as long as the Mac is busy.
    func readFramesLeftBefore() {
        indexer.chunkWasSealed(startingAt: Self.leftBefore)
    }

    /// Since when the frames an earlier run left are done before the others that wait.
    private static var leftBefore: Date { .now.addingTimeInterval(-86_400) }

    /// Has the text of the frames that wait in the library read, until none waits or
    /// `shouldDefer` says to stop. Returns whether none waits.
    func readWaitingFrames(shouldDefer: @escaping @Sendable () -> Bool) async -> Bool {
        // A scheduled read can fall between capture turns, or while capture cannot restart.
        guard !Task.isCancelled, !shouldDefer() else { return false }
        await pipeline.sealOverdue()?.value
        guard !Task.isCancelled else { return false }
        return await indexer.readWaitingFrames(shouldDefer: shouldDefer)
    }

    /// Has the pictures of the frames that wait in the library found, until none waits or
    /// `shouldDefer` says to stop. Returns whether none waits.
    func lookAtWaitingFrames(shouldDefer: @escaping @Sendable () -> Bool) async -> Bool {
        await pictureIndexer?.lookAtWaitingFrames(shouldDefer: shouldDefer) ?? true
    }

    /// Has the frames captured since `date` read and looked at for pictures at
    /// user-initiated priority until `lower()`, those that wait in the library too. Returns `true` once
    /// none of them waits in the library, `false` when that cannot be said: the work
    /// failed or was given up, or the raise ended before.
    func raise(since date: Date) async -> Bool {
        raisedSince = date
        async let pictures = { [pictureIndexer] in await pictureIndexer?.raise(since: date) ?? true }()
        let text = await indexer.raise(since: date)
        return await pictures && text
    }

    /// Ends the raise: frames are done at background priority again.
    func lower() {
        raisedSince = nil
        indexer.lower()
        pictureIndexer?.lower()
    }

    /// How many frames captured since `date` wait for their text to be read, and how many,
    /// with the picture models installed and supported, for their pictures to be found.
    func framesAwaiting(since date: Date) async -> (text: Int, pictures: Int) {
        guard let waiting = try? await library.framesAwaiting(since: date) else { return (0, 0) }
        return (waiting.text, pictureIndexer?.isSupported == true ? waiting.pictures : 0)
    }

    /// Has the pictures of frames found with installed models from now on, or no longer
    /// when `encoder` is `nil`.
    func setPictureEncoder(_ encoder: PictureEncoder?) async {
        let previous = pictureIndexer
        pictureIndexer = encoder.map { PictureIndexer(library: library, encoder: $0, clock: clock) }
        // A raise in force holds for the new indexer too.
        if let raisedSince, let pictureIndexer { Task { await pictureIndexer.raise(since: raisedSince) } }
        await pipeline.setPictureIndexer(pictureIndexer)
        pictureIndexer?.chunkWasSealed(startingAt: Self.leftBefore)
        previous?.giveUpWaitingFrames()
        await previous?.drain()
    }

    /// A display notification during shutdown must not supersede the round sealing the files.
    var isSuspended = false {
        didSet {
            if isSuspended && !oldValue {
                restartTask?.cancel()
                _ = recorder.newRound()
            }
        }
    }

    /// An image can be waiting on another queue while cancellation runs its handlers.
    func retireRound() -> Int {
        recorder.newRound()
    }

    /// Brings capture in line with the preferences. Called at launch and whenever they change.
    @discardableResult
    func restart(after delay: Duration, in requestedRound: Int? = nil) -> Task<Void, Never> {
        guard !isSuspended else { return Task {} }
        let round = requestedRound ?? retireRound()
        guard recorder.isCurrent(round) else { return Task {} }
        restartTask?.cancel()
        let task = Task { [clock] in
            try? await clock.sleep(for: delay)
            guard recorder.isCurrent(round), !Task.isCancelled else { return }
            await synchronize(round)
        }
        restartTask = task
        return task
    }

    /// The way to take images of a display for the live picture at "Now": only while the
    /// screen is being recorded. The picture is the screen as it is, excluded apps included,
    /// and is never recorded. A restart of capture ends it: each image it is asked for then fails.
    func liveSource(of displayID: CGDirectDisplayID) async -> (@Sendable () async throws -> ScreenImage)? {
        guard state == .capturing else { return nil }
        return await recorder.liveSource(of: displayID)
    }

    /// Makes the captured frames needed for a moment readable from disk. A scroll
    /// through older recordings does not wait on capture or cut short a newer movie.
    func sealForViewing(through date: Date = .distantFuture) async {
        await pipeline.seal(through: date)
    }

    /// Stops capture and finishes all files. Frames that wait for their text or their
    /// pictures are given up, however many there are, and the frame in work is stopped:
    /// they are done from their chunks the next time the waiting work runs.
    ///
    /// A deletion and quitting can both ask for it: whoever asks while it is under way waits
    /// for that one, so that nobody goes on before the files are finished.
    func endCapture() async {
        if let ending { return await ending.value }
        let task = Task { await finishCapture() }
        ending = task
        await task.value
    }

    private func finishCapture() async {
        defer { ending = nil }
        let round = recorder.newRound()
        restartTask?.cancel()
        await recorder.stop(in: round)
        // Capture begun again meanwhile is not stopped, but what was taken before is stored.
        await pipeline.seal()
        guard recorder.isCurrent(round) else { return }
        indexer.giveUpWaitingFrames()
        pictureIndexer?.giveUpWaitingFrames()
        isTakingImages = false
        state = .paused
    }

    #if DEBUG || TESTABLE_BUILD
    /// Lets the stage and unit tests show a failure without starting capture.
    func show(_ state: State) {
        self.state = state
    }
    #endif

    /// Returns once no indexer has a frame in work. After `endCapture` that is when
    /// nothing reads or writes a frame any more: the frame in work has stopped.
    func finishFrameInWork() async {
        await indexer.drain()
        await pictureIndexer?.drain()
    }

    /// Ends capture and waits until nothing reads or writes a frame any more, before deleting data.
    func shutDown() async {
        await endCapture()
        await finishFrameInWork()
    }

    private func permissionsDidChange() {
        guard state != .paused, state != .turnedOff else { return }
        let answer = permissions.state(of: .screenRecording)
        guard answer != .unknown else { return }
        if state == .checkingPermission || (state == .needsPermission) == answer.isGranted {
            restart(after: .zero)
        }
    }

    /// Frames stopped being stored, or are stored again, while images are taken.
    private func storageDidChange() {
        if isTakingImages { showTakingImages() }
    }

    private func showTakingImages() {
        state = switch pipeline.storage {
        case .storing: .capturing
        case .notStoring(let failure): .couldNotSave(failure)
        }
    }

    private func synchronize(_ round: Int) async {
        let stopped: State?
        if !preferences.isRecordingEnabled {
            stopped = .paused
        } else if !preferences.records(.screen) {
            stopped = .turnedOff
        } else if screen.areDisplaysAsleep() {
            stopped = .displaysAsleep
        } else {
            // Asking can itself announce a changed permission and cause a new restart.
            let permission = await permissions.ask(.screenRecording)
            guard recorder.isCurrent(round) else { return }
            stopped = switch permission {
            case .allowed, .limited: nil
            case .unknown: .checkingPermission
            case .refused, .notDecided: .needsPermission
            }
        }
        if let stopped {
            await recorder.stop(in: round)
            guard recorder.isCurrent(round) else { return }
            await pipeline.seal()
            guard recorder.isCurrent(round) else { return }
            isTakingImages = false
            state = stopped
            return
        }
        do {
            let configuration = CaptureConfiguration(
                interval: preferences.captureInterval, excludedApps: ExcludedApps(preferences.excludedBundleIDs, counterparts: counterparts)
            )
            try await recorder.start(configuration, in: round)
            guard recorder.isCurrent(round) else { return }
            // A display that is no longer there leaves its chunk to be finished here.
            await pipeline.sealChunks(except: await recorder.displayIDs)
            guard recorder.isCurrent(round) else { return }
            isTakingImages = true
            showTakingImages()
            NotificationCenter.default.post(name: .captureDidRestart, object: self)
        } catch {
            guard recorder.isCurrent(round) else { return }
            logger.error("Could not start capture: \(error.localizedDescription)")
            isTakingImages = false
            // The permission can be withdrawn while the app runs; anything else is a failure.
            await permissions.check(.screenRecording).value
            guard recorder.isCurrent(round) else { return }
            state = permissions.isGranted(.screenRecording) ? .couldNotStart : .needsPermission
            // A display that gave no image may give one later; nothing else would ask again.
            if recorder.isCurrent(round), state == .couldNotStart { restart(after: Self.retryDelay) }
        }
    }
}
