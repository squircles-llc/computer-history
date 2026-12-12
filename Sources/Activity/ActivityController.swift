import AppKit
import Carbon

extension Notification.Name {
    /// Posted by `ActivityController` when whether the log writes changed other than by the
    /// Recording switch: when it starts and when it shuts down.
    static let activityLogDidChange = Notification.Name("ActivityController.logDidChange")
}

/// Runs the activity log for the app: creates the recorder and its sources, tells it when
/// the system announces a change, and keeps it in line with the preferences.
final class ActivityController {
    nonisolated static let applicationLaunchedKind = "applicationLaunched"
    nonisolated static let applicationQuitKind = "applicationQuit"
    /// The kinds of span during which the screen was not recorded.
    nonisolated static let unrecordedKinds: Set<String> = [
        SpanRecord.unavailableKind, SessionStateSource.asleepKind, SessionStateSource.displaysAsleepKind,
    ]

    /// Whether a span of one of `unrecordedKinds` is a stretch without pictures. Of the
    /// sources that were not available, only the screen and the whole log take the pictures
    /// with them: without the Accessibility permission, or without sound, the screen is
    /// still recorded.
    nonisolated static func isUnrecorded(_ span: SpanRecord) -> Bool {
        span.kind != SpanRecord.unavailableKind
            || span.identifier == Permission.screenRecording.identifier || span.identifier == ActivityRecorder.logIdentifier
    }

    private nonisolated struct ApplicationValue: Encodable {
        let name: String
        let version: String?
    }

    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let announcements: SystemAnnouncements
    private let recorder: ActivityRecorder
    private let session: SessionStateSource
    private let windows: any StateSource
    private let nowPlaying: NowPlayingSource
    private let input: InputEventRecorder
    private let inputSource: any InputEventSource
    private let onPauseRecorded: @Sendable () -> Void
    private var isPaused: Bool?
    /// Whether the log has started and not shut down.
    private var isStarted = false
    /// Told what holds after each read of every source, as the log keeps it.
    var onRead: (([StateReading], Date) -> Void)?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    /// - Parameters:
    ///   - permissions: Announces a permission given or taken away.
    ///   - sources: What the log reads of the Mac.
    ///   - displaysAreAsleep: Whether every display sleeps, the test that screen capture also waits on.
    ///   - announcements: Where the system says what changed.
    ///   - soundStatus: What sound capture records, for the log to keep.
    ///   - captureState: The state of screen capture, for the log to keep.
    ///   - onPauseRecorded: Called once the log holds that recording was paused or resumed.
    init(
        library: Library, preferences: Preferences, permissions: PermissionMonitor, sources: ActivitySources,
        displaysAreAsleep: @escaping @Sendable () -> Bool, announcements: SystemAnnouncements, clock: any Clock<Duration>,
        soundStatus: SoundCaptureStatusBox, captureState: CaptureStateBox, onPauseRecorded: @escaping @Sendable () -> Void
    ) {
        self.onPauseRecorded = onPauseRecorded
        self.preferences = preferences
        self.permissions = permissions
        self.announcements = announcements
        session = sources.session
        windows = sources.windows
        let device = DeviceIdentity.current
        nowPlaying = NowPlayingSource(methods: sources.nowPlaying { (try? await library.playingApplications(onDevice: device.identifier)) ?? [] })
        let readings = ReadingsRelay()
        recorder = ActivityRecorder(
            library: library,
            sources: [session, windows, nowPlaying] + sources.others + [
                PermissionStateSource(isGranted: permissions.states.isGranted), SoundStateSource(status: soundStatus), CaptureStateSource(state: captureState),
            ],
            clock: clock, displaysAreAsleep: displaysAreAsleep,
            onRead: { [readings] in readings.send($0) }
        )
        input = InputEventRecorder(log: recorder, context: sources.inputContext)
        inputSource = sources.input
        readings.controller = self
    }

    /// Takes the recorder's readings to the main actor.
    private nonisolated final class ReadingsRelay: Sendable {
        @MainActor weak var controller: ActivityController?

        func send(_ readings: [StateReading]) {
            let date = Date()
            Task { @MainActor in controller?.onRead?(readings, date) }
        }
    }

    /// Whether the log writes now: it has started, and recording is not paused. Read from the
    /// preferences themselves, so that it is right also for whoever hears of their change first.
    var isLogging: Bool { isStarted && preferences.isRecordingEnabled }

    /// Has the log read every source now.
    func readNow() {
        recorder.refresh()
    }

    /// Records something that happened now.
    func record<Value: Encodable>(event kind: String, identifier: String?, value: Value, bundleID: String?) {
        recorder.record(event: kind, identifier: identifier, value: value, bundleID: bundleID)
    }

    isolated deinit {
        inputSource.stop()
        for observer in observers { observer.center.removeObserver(observer.token) }
    }

    /// Begins the log and starts listening for the system's announcements.
    func start() {
        applyPreferences()
        recorder.start()
        if !isStarted {
            isStarted = true
            NotificationCenter.default.post(name: .activityLogDidChange, object: self)
        }
        // Events are handled one after another in the order they came, so that what one finds
        // (a private window in front at a copy) holds for those after it.
        let inputOrder = OrderedTasks(priority: .userInitiated)
        inputSource.start { [input] event, date in
            inputOrder.add { await input.handle(event, at: date) }
        }
        guard observers.isEmpty else { return }
        let workspace = announcements.workspace
        let distributed = announcements.distributed
        observe(workspace, NSWorkspace.willSleepNotification) { [session, recorder] _ in
            session.systemWillSleep(at: Date())
            recorder.refresh(announcing: [SessionStateSource.asleepKind])
        }
        observe(workspace, NSWorkspace.didWakeNotification) { [session, recorder] _ in
            session.systemDidWake()
            recorder.refresh(announcing: [SessionStateSource.asleepKind])
        }
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            observe(workspace, name) { [recorder] _ in recorder.refresh(announcing: [SessionStateSource.displaysAsleepKind]) }
        }
        // The lock has no public announcement. These two names are what the system posts;
        // if they ever stop, the lock is still found by asking, a few seconds late.
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            observe(distributed, Notification.Name(name)) { [recorder] _ in
                recorder.refresh(announcing: [SessionStateSource.screenLockedKind])
            }
        }
        observe(distributed, Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)) { [recorder] _ in
            recorder.refresh(announcing: [SystemStateSource.inputSourceKind])
        }
        observe(announcements.application, NSApplication.didChangeScreenParametersNotification) { [recorder] _ in
            recorder.refresh(announcing: [SystemStateSource.displayKind])
        }
        observe(workspace, NSWorkspace.didActivateApplicationNotification) { [recorder, input] _ in
            recorder.refresh(announcing: [SpanRecord.windowKind])
            // What was typed belongs to the app it was typed in.
            Task { await input.finishTyping() }
        }
        observe(workspace, NSWorkspace.didLaunchApplicationNotification) { [recorder] notification in
            Self.record(Self.applicationLaunchedKind, from: notification, with: recorder)
        }
        observe(workspace, NSWorkspace.didTerminateApplicationNotification) { [recorder] notification in
            Self.record(Self.applicationQuitKind, from: notification, with: recorder)
        }
        observe(.default, .preferencesDidChange, of: preferences) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPreferences() }
        }
        // A permission given or taken away ends or begins its span of "not available" at
        // once. The listener for input is set up again, since key events reach a listener
        // only as the Accessibility permission allows.
        observe(.default, .permissionsDidChange, of: permissions) { [weak self, recorder] _ in
            recorder.refresh(announcing: [SpanRecord.unavailableKind])
            MainActor.assumeIsolated { self?.inputSource.restart() }
        }
    }

    /// The window in front at `date`, read now, for the frame captured then. `nil` when no
    /// window is in front, when its app is excluded, and while the log is not written. A
    /// private window has no frame: the frame shows what is behind it.
    nonisolated func frontWindow(at date: Date) async -> FrontWindow? {
        for recorded in await recorder.read(windows, at: date) {
            guard let window = try? JSONDecoder().decode(WindowValue.self, from: Data(recorded.reading.value.utf8)),
                  window.isFront else { continue }
            return FrontWindow(spanID: recorded.spanID, frame: window.contentFrame)
        }
        return nil
    }

    /// Whether what plays on this Mac can be read: `false` once the system answered no way of
    /// asking while an app played, until the app runs again.
    nonisolated var canReadNowPlaying: Bool { nowPlaying.method != nil }

    /// Has the log read at once the state of screen capture, which just changed.
    func captureStateDidChange() {
        recorder.refresh(announcing: [SpanRecord.unavailableKind])
    }

    /// Has the log read at once what sound capture records, which just changed.
    func soundStatusDidChange() {
        recorder.refresh(announcing: SoundStateSource.announcedKinds)
    }

    /// Ends every open span, before quitting or deleting data.
    func shutDown() async {
        if isStarted {
            isStarted = false
            NotificationCenter.default.post(name: .activityLogDidChange, object: self)
        }
        inputSource.stop()
        await input.finishTyping()
        await recorder.stop()
    }

    private func applyPreferences() {
        let isPaused = !preferences.isRecordingEnabled
        recorder.configure(isPaused: isPaused, excludedBundleIDs: preferences.excludedBundleIDs)
        if isPaused != self.isPaused {
            self.isPaused = isPaused
            Task { [recorder, onPauseRecorded] in
                await recorder.drain()
                onPauseRecorded()
            }
        }
        Task { [input, preferences] in
            await input.configure(recordsTypedText: preferences.recordsTypedText, recordsClipboard: preferences.recordsClipboard)
        }
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name, of object: AnyObject? = nil, handler: @escaping @Sendable (Notification) -> Void
    ) {
        observers.append((center, center.addObserver(forName: name, object: object, queue: .main, using: handler)))
    }

    private nonisolated static func record(_ kind: String, from notification: Notification, with recorder: ActivityRecorder) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = application.bundleIdentifier else { return }
        let version = application.bundleURL.flatMap { Bundle(url: $0) }?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        recorder.record(
            event: kind, identifier: bundleID,
            value: ApplicationValue(name: application.localizedName ?? "", version: version), bundleID: bundleID
        )
    }
}
