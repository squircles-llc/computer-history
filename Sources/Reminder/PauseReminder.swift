import UserNotifications

/// Reminds the user, once, an hour after they paused recording, with a button that
/// resumes it. The reminder is set when recording is paused and taken back when it is
/// resumed, so it is the system that delivers it, also while the app is not running.
final class PauseReminder: NSObject, UNUserNotificationCenterDelegate {
    /// How long recording stays paused before the reminder.
    static let delay: TimeInterval = 3600
    nonisolated static let identifier = "pauseReminder"
    private nonisolated static let category = "pauseReminder"
    private nonisolated static let resumeAction = "resume"

    /// What a reminder is set as and taken back with: the system's notification centre,
    /// or a test's own.
    struct Scheduler {
        /// Sets the reminder to come after a delay, unless `replacing` is false and one is
        /// already set.
        var set: (_ delay: TimeInterval, _ replacing: Bool) -> Void
        var remove: () -> Void
    }

    private let preferences: Preferences
    private let scheduler: Scheduler
    /// Whether recording was paused when last looked at.
    private var wasPaused: Bool?
    var onResume: (() -> Void)?

    init(preferences: Preferences, scheduler: Scheduler? = nil) {
        self.preferences = preferences
        self.scheduler = scheduler ?? Self.systemScheduler()
        super.init()
        if scheduler == nil {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            center.setNotificationCategories([UNNotificationCategory(
                identifier: Self.category,
                actions: [UNNotificationAction(identifier: Self.resumeAction, title: "Resume Recording")],
                intentIdentifiers: []
            )])
        }
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        update()
    }

    /// Sets the reminder when recording was just paused, and takes it back when recording
    /// was resumed or reminders were turned off. At launch, a reminder already set for a
    /// pause that goes on is left as it is, so that it still comes an hour after the pause.
    private func update() {
        let isPaused = !preferences.isCaptureEnabled
        defer { wasPaused = isPaused }
        guard isPaused, preferences.remindsWhenPaused else {
            scheduler.remove()
            return
        }
        guard wasPaused != true else { return }
        scheduler.set(Self.delay, wasPaused != nil)
    }

    private static func systemScheduler() -> Scheduler {
        Scheduler(
            set: { delay, replacing in
                Task {
                    let center = UNUserNotificationCenter.current()
                    // Asked for at the first pause, when what it is for is plain.
                    guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
                    if !replacing, await center.pendingNotificationRequests().contains(where: { $0.identifier == identifier }) { return }
                    let content = UNMutableNotificationContent()
                    content.title = "Recording Paused"
                    content.body = "Computer History has not recorded your screen for an hour."
                    content.categoryIdentifier = category
                    content.sound = .default
                    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
                    try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
                }
            },
            remove: {
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
            }
        )
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == Self.resumeAction else { return }
        await MainActor.run { onResume?() }
    }

    /// The reminder shows as a banner also while the app is in front.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
