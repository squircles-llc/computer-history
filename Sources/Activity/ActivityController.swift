import AppKit
import Carbon
import Synchronization

extension Notification.Name {
    /// Posted by `ActivityController` when what the log does changed other than by the
    /// Recording switch: it started or stopped, every display slept or woke, or what plays can
    /// no longer be read.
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

    /// Whether a span is a stretch without pictures. Of the
    /// sources that were not available, only the screen and the whole log take the pictures
    /// with them: without the Accessibility permission, or without sound, the screen is
    /// still recorded.
    nonisolated static func isUnrecorded(_ span: SpanRecord) -> Bool {
        guard span.kind == SpanRecord.unavailableKind else { return unrecordedKinds.contains(span.kind) }
        return span.identifier == Permission.screenRecording.identifier || span.identifier == ActivityRecorder.logIdentifier
    }

    fileprivate nonisolated struct ApplicationValue: Encodable {
        let name: String
        let version: String?
    }

    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let announcements: SystemAnnouncements
    /// Where apps' launches and quits are recorded, away from the main thread.
    private let applicationEvents: ApplicationEvents
    private let recorder: ActivityRecorder
    private let session: SessionStateSource
    private let windows: any StateSource
    /// Those of the log's sources with a state that only the main thread may read.
    private let others: [any StateSource]
    private let nowPlaying: NowPlayingSource
    private let input: InputEventRecorder
    private let inputSource: any InputEventSource
    let importer: BiomeImporter
    private var observesSystem = false
    /// Told what holds after each read of every source, as the log keeps it.
    var onRead: (([StateReading], Date) -> Void)?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    /// - Parameters:
    ///   - permissions: Announces a permission given or taken away.
    ///   - sources: What the log reads of the Mac.
    ///   - displaysAreAsleep: Whether every display sleeps, the test that screen capture also waits on.
    ///   - announcements: Where the system says what changed.
    ///   - captureState: The state of screen capture, for the log to keep.
    ///   - makeImporter: Waits for the log's pause and switch spans before reading.
    init(
        library: Library, preferences: Preferences, permissions: PermissionMonitor, sources: ActivitySources,
        displaysAreAsleep: @escaping @Sendable () -> Bool, announcements: SystemAnnouncements, clock: any Clock<Duration>,
        captureState: CaptureStateBox, makeImporter: (ActivityRecorder) -> BiomeImporter
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.announcements = announcements
        session = sources.session
        windows = sources.windows
        others = sources.others
        nowPlaying = NowPlayingSource(methods: sources.nowPlaying)
        applicationEvents = ApplicationEvents(version: sources.applicationVersion)
        let readings = ReadingsRelay()
        recorder = ActivityRecorder(
            library: library,
            sources: [session, windows, nowPlaying] + sources.others + [
                PermissionStateSource(state: permissions.states.state(of:)), CaptureStateSource(state: captureState),
            ],
            counterparts: sources.counterparts, clock: clock, displaysAreAsleep: displaysAreAsleep,
            onRead: { [readings] in readings.send($0) },
            onStatusChange: { [readings] _ in readings.statusDidChange() }
        )
        importer = makeImporter(recorder)
        input = InputEventRecorder(log: recorder, context: sources.inputContext, clock: clock)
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

        func statusDidChange() {
            Task { @MainActor in
                guard let controller else { return }
                NotificationCenter.default.post(name: .activityLogDidChange, object: controller)
            }
        }
    }

    /// What the log says of itself, read at once: whether it writes now (it has started, as the
    /// log itself says, and recording is not paused), and whether every display sleeps as it
    /// last read them, when nothing on the screen, such as the text of windows, is read. The
    /// switch is read from the preferences themselves, so that it is right also for whoever
    /// hears of their change first.
    var logStatus: (isLogging: Bool, displaysAreAsleep: Bool) {
        let status = recorder.status
        return (status.isRunning && preferences.isRecordingEnabled, status.displaysAreAsleep)
    }

    private func readMainThread() {
        for source in others { source.readMainThread() }
    }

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
        applicationEvents.open()
        readMainThread()
        applyPreferences(starting: true)
        // Events are handled one after another in the order they came.
        inputSource.start { [input] event, date in
            input.receive(event, at: date)
        }
        guard !observesSystem else { return }
        observesSystem = true
        let workspace = announcements.workspace
        let distributed = announcements.distributed
        observe(workspace, NSWorkspace.willSleepNotification) { [session, recorder, input] _ in
            // What was typed is written before the Mac sleeps, not when it wakes.
            input.endTyping()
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
        observe(distributed, Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)) { [weak self, recorder] _ in
            MainActor.assumeIsolated { self?.readMainThread() }
            recorder.refresh(announcing: [SystemStateSource.inputSourceKind])
        }
        observe(announcements.application, NSApplication.didChangeScreenParametersNotification) { [weak self, recorder] _ in
            MainActor.assumeIsolated { self?.readMainThread() }
            recorder.refresh(announcing: [SystemStateSource.displayKind])
        }
        // An app that comes to the front does not end the typing: each typed key is
        // recorded under the app that had the keyboard at the key, and a run of typing is
        // written only at its end, so that no part of it is stored before every key of it
        // is known to be kept.
        observe(workspace, NSWorkspace.didActivateApplicationNotification) { [recorder] _ in
            recorder.refresh(announcing: [SpanRecord.windowKind])
        }
        observe(workspace, NSWorkspace.didLaunchApplicationNotification) { [recorder, applicationEvents] notification in
            applicationEvents.record(Self.applicationLaunchedKind, from: notification, with: recorder)
        }
        observe(workspace, NSWorkspace.didTerminateApplicationNotification) { [recorder, applicationEvents] notification in
            applicationEvents.record(Self.applicationQuitKind, from: notification, with: recorder)
        }
        // A permission given or taken away ends or begins its span of "not available" at
        // once. The listener for input is set up again, since key events reach a listener
        // only as the Accessibility permission allows.
        observe(.default, .permissionsDidChange, of: permissions) { [weak self, recorder] _ in
            recorder.refresh(announcing: [SpanRecord.unavailableKind])
            MainActor.assumeIsolated { if let self, self.observesSystem { self.inputSource.restart() } }
        }
        // What plays can stop being readable while the app runs; what says whether it can be
        // read hears of it as of any other change of the log.
        observe(.default, NowPlayingSource.methodDidChange, of: nowPlaying) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                NotificationCenter.default.post(name: .activityLogDidChange, object: self)
            }
        }
    }

    /// Submit the observation while the sample still belongs to its capture round.
    /// Only a completed observation can distinguish the desktop from a discarded read.
    nonisolated func frontWindow(on display: UInt32, at date: Date) -> Task<FrontWindow.Observation, Never> {
        recorder.frontWindow(windows, on: display, at: date)
    }

    /// Whether what plays on this Mac can be read: `false` once the system answered no way of
    /// asking while an app played, until the app runs again.
    nonisolated var canReadNowPlaying: Bool { nowPlaying.method != nil }

    /// Has the log read at once the state of screen capture, which just changed.
    func captureStateDidChange() {
        recorder.refresh(announcing: [SpanRecord.unavailableKind])
    }

    /// The next change can arrive before the recorder handles this one.
    func soundStatusDidChange(to status: SoundCaptureStatus) {
        recorder.soundChanged(to: status)
    }

    /// A handler can submit an event after awaiting its context. End the run of typing
    /// behind all earlier handlers first, then wait for the writes they submitted.
    func settle() async {
        await applicationEvents.recorded()
        await input.endTyping().value
        await recorder.drain()
        await importer.settle()
    }

    /// Writes and commits what the log holds, also changes that were lost with their
    /// transaction, before records of apps are deleted. Returns whether all of it is committed.
    func save() async -> Bool {
        await applicationEvents.recorded()
        await input.endTyping().value
        return await recorder.save()
    }

    /// Ends every open span, before quitting or deleting data.
    func shutDown() async {
        // A launch or quit announced from here on would come after the spans end.
        applicationEvents.close()
        await applicationEvents.recorded()
        inputSource.stop()
        await input.endTyping().value
        await recorder.stop()
        await importer.settle()
    }

    /// Called only after the deletion itself has committed.
    func discardDeleted() async {
        await recorder.discardDeleted()
    }

    /// A pass cannot commit between the timestamp of a change and its submission to the log.
    /// `counterpartsChanged`: an app's counterparts changed (`AppCounterparts`), so the
    /// excluded apps are worked out again.
    func applyPreferences(starting: Bool = false, counterpartsChanged: Bool = false) {
        let isPaused = !preferences.isRecordingEnabled
        let turnedOff = preferences.turnedOffSources
        let excluded = preferences.excludedBundleIDs
        let before = recorder.configuration
        guard starting || counterpartsChanged || isPaused != before.isPaused || turnedOff != before.turnedOff || excluded != before.excludedBundleIDs else { return }
        var uptime: TimeInterval = 0
        importer.configure(turnedOff: turnedOff) {
            let moment = recorder.configure(isPaused: isPaused, excludedBundleIDs: excluded, turnedOff: turnedOff, counterpartsChanged: counterpartsChanged)
            uptime = moment.uptime
            if starting { recorder.start(at: moment.date) }
            return recorder.submitted()
        }
        let choices = recorder.configuration
        input.configure(choices)
        inputSource.configure(choices, at: uptime)
        if isPaused || turnedOff.contains(.nowPlaying) { nowPlaying.stopListening() }
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name, of object: AnyObject? = nil, handler: @escaping @Sendable (Notification) -> Void
    ) {
        observers.append((center, center.addObserver(forName: name, object: object, queue: .main, using: handler)))
    }
}

/// Records apps' launches and quits one at a time, in the order they came. Each reads the app's
/// version from its bundle, which can wait on a volume that does not answer, so none is read
/// on the main thread.
private nonisolated final class ApplicationEvents: Sendable {
    private let queue = DispatchQueue(label: "Activity.ApplicationEvents", qos: .utility)
    private let version: @Sendable (URL) -> String?
    /// Whether new launches and quits are taken: not after `close()`, until `open()`.
    private let isOpen = Mutex(true)

    init(version: @escaping @Sendable (URL) -> String?) {
        self.version = version
    }

    func open() { isOpen.withLock { $0 = true } }

    func close() { isOpen.withLock { $0 = false } }

    func record(_ kind: String, from notification: Notification, with recorder: ActivityRecorder) {
        guard isOpen.withLock({ $0 }),
              let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = application.bundleIdentifier else { return }
        // The event is of the moment it was announced, under the choices in force then.
        let date = Date()
        let choices = recorder.configuration
        let name = application.localizedName ?? ""
        let url = application.bundleURL
        let version = version
        queue.async {
            let value = url.flatMap { url in
                SystemCallThreads.bundleReads.runWaiting("version \(url.path)", group: bundleID.lowercased()) { version(url) } ?? nil
            }
            recorder.record(
                event: kind, identifier: bundleID, value: ActivityController.ApplicationValue(name: name, version: value), bundleID: bundleID, at: date, under: choices
            )
        }
    }

    /// Returns once every launch and quit taken before it is handed to the recorder.
    func recorded() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { done.resume() } }
    }
}
