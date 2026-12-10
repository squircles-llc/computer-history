import AppKit
import OSLog

extension Notification.Name {
    static let captureStateDidChange = Notification.Name("CaptureController.stateDidChange")
    /// Posted after recordings older than the retention period were deleted.
    static let libraryDidDeleteRecordings = Notification.Name("Library.didDeleteRecordings")
}

/// Starts and stops screen capture in response to the user, preferences, and the system.
final class CaptureController {
    nonisolated enum State: Equatable, Sendable {
        case paused
        case capturing
        /// Capture is wanted but macOS has not granted screen recording access.
        case needsPermission
        /// Capture is wanted and allowed, but it could not start or frames cannot be stored.
        case failed
        /// Capture is wanted, but the displays are asleep and show nothing. It starts again
        /// when they wake.
        case displaysAsleep
    }

    private(set) var state: State = .paused {
        didSet {
            guard state != oldValue else { return }
            stateBox.set(state)
            NotificationCenter.default.post(name: .captureStateDidChange, object: self)
        }
    }

    private let stateBox: CaptureStateBox
    private let preferences: Preferences
    private let pipeline: CapturePipeline
    private let indexer: TextIndexer
    /// Absent while the picture models are not installed.
    private var pictureIndexer: PictureIndexer?
    private let library: Library
    private let imageProvider: FrameImageProvider
    private var recorder: ScreenRecorder!
    private var restartTask: Task<Void, Never>?
    private var waitingFrameWork: WaitingFrameWork?
    /// Whether images of the screen are being taken, whatever becomes of them.
    private var isTakingImages = false
    /// How long after capture could not start it is tried again.
    private static let retryDelay: Duration = .seconds(30)
    private let logger = Logger(subsystem: "Capture", category: "CaptureController")

    /// - Parameters:
    ///   - stateBox: Where the state is kept for the activity log to read.
    ///   - frontWindow: Reports the window in front at the time a frame was taken.
    init(
        library: Library, seeds: IdentifierSeeds, preferences: Preferences, imageProvider: FrameImageProvider, stateBox: CaptureStateBox,
        frontWindow: @escaping @Sendable (Date) async -> FrontWindow?
    ) {
        self.stateBox = stateBox
        self.preferences = preferences
        self.library = library
        self.imageProvider = imageProvider
        indexer = TextIndexer(library: library, imageProvider: imageProvider)
        pipeline = CapturePipeline(library: library, indexer: indexer, seeds: seeds, frontWindow: frontWindow)
        pipeline.observeStorage { [weak self] isStoring in
            Task { @MainActor in self?.storageDidChange(isStoring: isStoring) }
        }
        recorder = ScreenRecorder(
            sink: { [pipeline] in pipeline.submit($0) },
            onInterruption: { [weak self] in Task { @MainActor in self?.restart(after: .seconds(2)) } }
        )
        let center = NotificationCenter.default
        center.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart(after: .zero) }
        }
        center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart(after: .seconds(1)) }
        }
        // Capture starts once the permission is given, and stops when it is taken away.
        center.addObserver(forName: .permissionsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.permissionsDidChange() }
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restart(after: .seconds(1)) }
            }
        }
    }

    /// Has the frames that wait in the library done, at times the system chooses, for as
    /// long as the app runs.
    func scheduleWaitingFrameWork() {
        guard waitingFrameWork == nil else { return }
        waitingFrameWork = WaitingFrameWork(textIndexer: indexer) { [weak self] in self?.pictureIndexer }
    }

    /// Has the pictures of frames found with installed models from now on, or no longer
    /// when `encoder` is `nil`.
    func setPictureEncoder(_ encoder: PictureEncoder?) async {
        let previous = pictureIndexer
        pictureIndexer = encoder.map { PictureIndexer(library: library, encoder: $0, imageProvider: imageProvider) }
        await pipeline.setPictureIndexer(pictureIndexer)
        previous?.giveUpWaitingFrames()
        await previous?.drain()
    }

    /// Applies the user's choice to capture or pause, and remembers it for the next launch.
    func setCaptureEnabled(_ isEnabled: Bool) {
        preferences.isCaptureEnabled = isEnabled
    }

    /// Brings capture in line with the preferences. Called at launch and whenever they change.
    func restart(after delay: Duration) {
        restartTask?.cancel()
        restartTask = Task {
            try? await Task.sleep(for: delay)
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
        let isGranted = Permission.screenRecording.isGranted
        if (state == .needsPermission) == isGranted, state != .paused { restart(after: .zero) }
    }

    /// Frames stopped being stored, or are stored again, while images are taken.
    private func storageDidChange(isStoring: Bool) {
        if state == .capturing, !isStoring { state = .failed }
        if state == .failed, isStoring, isTakingImages { state = .capturing }
    }

    private func synchronize() async {
        await indexer.setUsesAdditionalLanguages(preferences.usesAdditionalLanguages)
        guard preferences.isCaptureEnabled else {
            await recorder.stop()
            await pipeline.seal()
            isTakingImages = false
            state = .paused
            return
        }
        // Displays that sleep show nothing and the window server lends no image of them, so
        // while every display sleeps capture waits for them to wake instead of failing and
        // trying again.
        guard !SessionStateSource.areDisplaysAsleep else {
            await recorder.stop()
            await pipeline.seal()
            isTakingImages = false
            state = .displaysAsleep
            return
        }
        guard Permission.screenRecording.isGranted || CGRequestScreenCaptureAccess() else {
            isTakingImages = false
            state = .needsPermission
            return
        }
        do {
            let configuration = CaptureConfiguration(
                interval: preferences.captureInterval, excludedBundleIDs: preferences.excludedBundleIDs
            )
            try await recorder.start(configuration)
            isTakingImages = true
            state = .capturing
        } catch {
            logger.error("Could not start capture: \(error.localizedDescription)")
            isTakingImages = false
            // The permission can be withdrawn while the app runs; anything else is a failure.
            state = Permission.screenRecording.isGranted ? .failed : .needsPermission
            // A display that gave no image may give one later; nothing else would ask again.
            if state == .failed { restart(after: Self.retryDelay) }
        }
    }
}
