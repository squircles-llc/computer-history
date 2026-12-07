import AppKit
import Carbon

/// Runs the activity log for the app: creates the recorder and its sources, tells it when
/// the system announces a change, and keeps it in line with the preferences.
final class ActivityController {
    nonisolated static let applicationLaunchedKind = "applicationLaunched"
    nonisolated static let applicationQuitKind = "applicationQuit"
    /// The kinds of span during which the screen was not recorded.
    nonisolated static let unrecordedKinds: Set<String> = [
        SpanRecord.unavailableKind, SessionStateSource.asleepKind, SessionStateSource.displaysAsleepKind,
    ]

    /// Whether a span of one of `unrecordedKinds` is a stretch without pictures. A missing
    /// permission for something else than the screen leaves the screen recorded.
    nonisolated static func isUnrecorded(_ span: SpanRecord) -> Bool {
        span.kind != SpanRecord.unavailableKind || span.identifier != PermissionStateSource.accessibilityIdentifier
    }

    private nonisolated struct ApplicationValue: Encodable {
        let name: String
        let version: String?
    }

    private let preferences: Preferences
    private let recorder: ActivityRecorder
    private let session = SessionStateSource()
    private let windows = WindowStateSource()
    private let windowContent: WindowContentSource
    private let input: InputEventRecorder
    private let inputMonitor: InputEventMonitor
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    init(library: Library, preferences: Preferences) {
        self.preferences = preferences
        let windowContent = WindowContentSource { [library] blocks in try? await library.blockIDs(for: blocks) }
        self.windowContent = windowContent
        recorder = ActivityRecorder(
            library: library,
            sources: [
                session, windows, windowContent, PermissionStateSource(), SelectionStateSource(), InputIdleSource(), AudioStateSource(), CameraStateSource(),
                SystemStateSource(),
            ]
        )
        input = InputEventRecorder(log: recorder) {
            await MainActor.run { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        }
        inputMonitor = InputEventMonitor(recorder: input)
    }

    /// Begins the log and starts listening for the system's announcements.
    func start() {
        applyPreferences()
        recorder.start()
        inputMonitor.start()
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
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
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [recorder] _ in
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
        observe(.default, .preferencesDidChange) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPreferences() }
        }
    }

    /// The window in front at `date`, read now, for the frame captured then. `nil` when no
    /// window is in front, when its app is excluded, and while the log is not written.
    nonisolated func frontWindow(at date: Date) async -> FrontWindow? {
        for recorded in await recorder.read(windows, at: date) {
            guard let window = try? JSONDecoder().decode(WindowValue.self, from: Data(recorded.reading.value.utf8)),
                  window.isFront else { continue }
            let frame = window.frame.flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
            return FrontWindow(spanID: recorded.spanID, title: window.title, frame: frame)
        }
        return nil
    }

    /// Ends every open span, before quitting or deleting data.
    func shutDown() async {
        inputMonitor.stop()
        await input.finishTyping()
        await recorder.stop()
    }

    private func applyPreferences() {
        recorder.configure(isPaused: !preferences.isCaptureEnabled, excludedBundleIDs: preferences.excludedBundleIDs)
        windowContent.setExcludedBundleIDs(preferences.excludedBundleIDs)
        Task { [input, preferences] in
            await input.configure(recordsTypedText: preferences.recordsTypedText, recordsClipboard: preferences.recordsClipboard)
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, handler: @escaping @Sendable (Notification) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: handler)))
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
