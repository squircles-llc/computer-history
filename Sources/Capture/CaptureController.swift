import AppKit
import OSLog

extension Notification.Name {
    static let captureStateDidChange = Notification.Name("CaptureController.stateDidChange")
    /// Posted after recordings were deleted: those older than the retention period, or all.
    static let libraryDidDeleteRecordings = Notification.Name("Library.didDeleteRecordings")
}

/// Starts and stops screen capture in response to the user, preferences, and the system.
final class CaptureController {
    nonisolated enum State: Equatable, Sendable {
        case paused
        case capturing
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
    private var restartTask: Task<Void, Never>?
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
    ///   - textReader: Reads the text of the frames.
    ///   - stateBox: Where the state is kept for the activity log to read.
    ///   - onStateChange: Called when the state changed, after `stateBox` has it.
    ///   - frontWindow: Reports the window in front at the time a frame was taken.
    init(
        library: Library, seeds: IdentifierSeeds, preferences: Preferences, permissions: PermissionMonitor, screen: ScreenSource,
        announcements: SystemAnnouncements, clock: any Clock<Duration>, textReader: any TextReader, stateBox: CaptureStateBox, onStateChange: @escaping () -> Void,
        frontWindow: @escaping @Sendable (Date) async -> FrontWindow?
    ) {
        self.stateBox = stateBox
        self.preferences = preferences
        self.permissions = permissions
        self.screen = screen
        self.onStateChange = onStateChange
        self.library = library
        self.clock = clock
        indexer = TextIndexer(library: library, clock: clock, reader: textReader)
        pipeline = CapturePipeline(library: library, indexer: indexer, seeds: seeds, frontWindow: frontWindow)
        pipeline.observeStorage { [weak self] storage in
            Task { @MainActor in self?.storageDidChange(storage) }
        }
        recorder = ScreenRecorder(
            clock: clock, displays: screen.displays,
            sink: { [pipeline] in pipeline.submit($0) },
            onInterruption: { [weak self] in Task { @MainActor in self?.restart(after: .seconds(2)) } }
        )
        observe(.default, .preferencesDidChange, of: preferences) { $0.restart(after: .zero) }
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

    /// Has the text of the frames that wait in the library read, until none waits or
    /// `shouldDefer` says to stop. Returns whether none waits.
    func readWaitingFrames(shouldDefer: @escaping @Sendable () -> Bool) async -> Bool {
        await indexer.readWaitingFrames(shouldDefer: shouldDefer)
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

    /// How many frames captured since `date` wait for their text to be read or, with the
    /// picture models installed, for their pictures to be found.
    func framesAwaiting(since date: Date) async -> Int {
        guard let waiting = try? await library.framesAwaiting(since: date) else { return 0 }
        return max(waiting.text, pictureIndexer == nil ? 0 : waiting.pictures)
    }

    /// Has the pictures of frames found with installed models from now on, or no longer
    /// when `encoder` is `nil`.
    func setPictureEncoder(_ encoder: PictureEncoder?) async {
        let previous = pictureIndexer
        pictureIndexer = encoder.map { PictureIndexer(library: library, encoder: $0) }
        // A raise in force holds for the new indexer too.
        if let raisedSince, let pictureIndexer { Task { await pictureIndexer.raise(since: raisedSince) } }
        await pipeline.setPictureIndexer(pictureIndexer)
        previous?.giveUpWaitingFrames()
        await previous?.drain()
    }

    /// Brings capture in line with the preferences. Called at launch and whenever they change.
    func restart(after delay: Duration) {
        restartTask?.cancel()
        restartTask = Task { [clock] in
            try? await clock.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await synchronize()
        }
    }

    /// Lends the newest image of a display that capture holds in memory, the screen as the
    /// newest frame shows it, to `body`; `nil` while capture holds none (paused, not
    /// allowed, not started yet). Nothing is copied or decoded.
    func withNewestImage<Result: Sendable>(of displayID: CGDirectDisplayID, _ body: @Sendable (CGImage) -> Result) async -> Result? {
        await recorder.withNewestImage(of: displayID, body)
    }

    /// Makes every captured frame readable from disk, for the timeline.
    func sealForViewing() async {
        await pipeline.seal()
    }

    /// Stops capture and finishes all files. Frames that wait for their text or their
    /// pictures are given up, however many there are, and the frame in work is stopped:
    /// they are done from their chunks the next time the waiting work runs.
    func endCapture() async {
        restartTask?.cancel()
        await recorder.stop()
        await pipeline.seal()
        indexer.giveUpWaitingFrames()
        pictureIndexer?.giveUpWaitingFrames()
        isTakingImages = false
        state = .paused
    }

    #if DEBUG
    /// Stands in a state as if capture had come to it: the stage's pictures of failures.
    func showOnStage(_ state: State) {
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
        let isGranted = permissions.isGranted(.screenRecording)
        if (state == .needsPermission) == isGranted, state != .paused { restart(after: .zero) }
    }

    /// Frames stopped being stored, or are stored again, while images are taken.
    private func storageDidChange(_ storage: CapturePipeline.Storage) {
        switch (state, storage) {
        case (.capturing, .notStoring(let failure)), (.couldNotSave, .notStoring(let failure)): state = .couldNotSave(failure)
        case (.couldNotSave, .storing) where isTakingImages: state = .capturing
        default: break
        }
    }

    private func synchronize() async {
        guard preferences.isRecordingEnabled else {
            await recorder.stop()
            await pipeline.seal()
            isTakingImages = false
            state = .paused
            return
        }
        // Displays that sleep show nothing and the window server lends no image of them, so
        // while every display sleeps capture waits for them to wake instead of failing and
        // trying again.
        guard !screen.areDisplaysAsleep() else {
            await recorder.stop()
            await pipeline.seal()
            isTakingImages = false
            state = .displaysAsleep
            return
        }
        // The first time, this shows the system's request for the screen.
        guard await permissions.ask(.screenRecording) == .allowed else {
            isTakingImages = false
            state = .needsPermission
            return
        }
        do {
            let configuration = CaptureConfiguration(
                interval: preferences.captureInterval, excludedBundleIDs: preferences.excludedBundleIDs
            )
            try await recorder.start(configuration)
            // A display that is no longer there leaves its chunk to be finished here.
            await pipeline.sealChunks(except: await recorder.displayIDs)
            isTakingImages = true
            state = .capturing
        } catch {
            logger.error("Could not start capture: \(error.localizedDescription)")
            isTakingImages = false
            // The permission can be withdrawn while the app runs; anything else is a failure.
            permissions.check()
            state = permissions.isGranted(.screenRecording) ? .couldNotStart : .needsPermission
            // A display that gave no image may give one later; nothing else would ask again.
            if state == .couldNotStart { restart(after: Self.retryDelay) }
        }
    }
}
