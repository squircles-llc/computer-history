import UserNotifications

/// Reminds the user, once, an hour after they paused recording, with a button that
/// resumes it. The reminder is set when recording is paused and taken back when it is
/// resumed, so it is the system that delivers it, also while the app is not running.
///
/// It is a notification, so it is set only while the user allows the app's notifications
/// (`Permission.notifications`). The permission monitor has the user asked at the first
/// pause, when what the notifications are for is plain; a reminder is set once they are
/// allowed, and none is while they are not.
final class PauseReminder: NSObject, UNUserNotificationCenterDelegate {
    /// How long recording stays paused before the reminder.
    static let delay: TimeInterval = 3600
    nonisolated static let identifier = "pauseReminder"
    fileprivate nonisolated static let category = "pauseReminder"
    fileprivate nonisolated static let resumeAction = "resume"

    /// What a reminder is set as and taken back with: the system's notification centre,
    /// or a test's own.
    struct Scheduler {
        /// Sets the reminder to come after a delay, unless `replacing` is false and one is
        /// already set.
        var set: (_ delay: TimeInterval, _ replacing: Bool) -> Void
        var remove: () -> Void
        /// Has the reminder's button answered by `delegate`.
        var prepare: (any UNUserNotificationCenterDelegate) -> Void = { _ in }
    }

    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let scheduler: Scheduler
    /// Whether a reminder was wanted when last looked at: recording paused, and reminders on.
    private var wasWanted: Bool?
    /// Whether notifications were allowed when last looked at.
    private var wasAllowed = false
    private var observers: [any NSObjectProtocol] = []
    var onResume: (() -> Void)?

    /// - Parameter permissions: Asked whether notifications are allowed, and to ask the user.
    init(preferences: Preferences, permissions: PermissionMonitor, scheduler: Scheduler) {
        self.preferences = preferences
        self.permissions = permissions
        self.scheduler = scheduler
        super.init()
        scheduler.prepare(self)
        for (name, object) in [(Notification.Name.preferencesDidChange, preferences as AnyObject), (.permissionsDidChange, permissions)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            })
        }
        update()
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Sets the reminder when recording was just paused, and takes it back when recording
    /// was resumed or reminders were turned off. At launch, a reminder already set for a
    /// pause that goes on is left as it is, so that it still comes an hour after the pause.
    /// Notifications allowed during a pause set it then, an hour ahead.
    private func update() {
        let isWanted = !preferences.isRecordingEnabled && preferences.remindsWhenPaused
        let isAllowed = permissions.isGranted(.notifications)
        defer { (wasWanted, wasAllowed) = (isWanted, isAllowed) }
        guard isWanted else {
            scheduler.remove()
            return
        }
        if wasWanted != true {
            if isAllowed {
                scheduler.set(Self.delay, wasWanted != nil)
            } else {
                // Shown only while the user has not decided. The answer comes back here as a
                // change of the permissions.
                Task { [permissions] in await permissions.ask(.notifications) }
            }
        } else if isAllowed, !wasAllowed {
            scheduler.set(Self.delay, false)
        }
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

extension PauseReminder.Scheduler {
    /// The system's notification centre.
    static var system: Self {
        let identifier = PauseReminder.identifier, category = PauseReminder.category
        return Self(
            set: { delay, replacing in
                Task {
                    let center = UNUserNotificationCenter.current()
                    if !replacing, await center.pendingNotificationRequests().contains(where: { $0.identifier == identifier }) { return }
                    let content = UNMutableNotificationContent()
                    content.title = "Recording Paused"
                    content.body = "Computer History has not recorded anything on this Mac for an hour."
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
            },
            prepare: { delegate in
                let center = UNUserNotificationCenter.current()
                center.delegate = delegate
                center.setNotificationCategories([UNNotificationCategory(
                    identifier: category,
                    actions: [UNNotificationAction(identifier: PauseReminder.resumeAction, title: "Resume Recording")],
                    intentIdentifiers: []
                )])
            }
        )
    }
}
