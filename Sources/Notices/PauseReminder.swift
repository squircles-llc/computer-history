import Foundation

/// Reminds the user, once, an hour after they paused recording, with a choice to resume it
/// and one to be reminded again an hour later.
/// The reminder is set when recording is paused and taken back when it is resumed, so it is
/// the system that delivers it, also while the app is not running.
///
/// It is a notification, so it is set only while the user allows the app's notifications
/// (`Permission.notifications`). The permission monitor has the user asked at the first
/// pause, when what the notifications are for is plain; a reminder is set once they are
/// allowed, and none is while they are not.
final class PauseReminder {
    /// How long recording stays paused before the reminder.
    static let delay: TimeInterval = 3600
    static let identifier = "pauseReminder"
    static let resumeChoice = "resume"
    static let remindLaterChoice = "remindLater"
    static let keepPausedChoice = "keepPaused"

    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let notices: Notices
    private let pausedSince: () async -> Date?
    private let formatter: () -> MomentFormatter
    /// Whether a reminder was wanted when last looked at: recording paused, and reminders on.
    private var wasWanted: Bool?
    /// Whether notifications were allowed when last looked at.
    private var wasAllowed = false
    private var observers: [any NSObjectProtocol] = []
    /// The newest piece of work begun (a setting of the reminder, a request to the user),
    /// which waits for the one before it.
    private var work: Task<Void, Never>?

    /// - Parameters:
    ///   - permissions: Asked whether notifications are allowed, and to ask the user.
    ///   - pausedSince: When the pause that goes on began, as the log holds it.
    ///   - formatter: How the time of the pause is written.
    init(
        preferences: Preferences, permissions: PermissionMonitor, notices: Notices, pausedSince: @escaping () async -> Date?,
        formatter: @escaping () -> MomentFormatter = { MomentFormatter() }
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.notices = notices
        self.pausedSince = pausedSince
        self.formatter = formatter
        // A reminder delivered while the app was not running is answered once the app runs.
        notices.register(notice())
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

    private static var resumeRecordingTitle: String {
        String(localized: "Resume Recording", comment: "A command that starts recording again after a pause.")
    }

    private static var remindLaterTitle: String {
        String(localized: "Remind Me in an Hour", comment: "An action of the notification and a button of the alert about paused recording: reminds the user again an hour later.")
    }

    /// The reminder: the notification and the alert its click opens. The notification's text
    /// is written when it is set, for the moment it will be delivered, so a pause of another
    /// day than that moment's says its day.
    func notice(pausedSince start: Date? = nil, deliveredAt delivery: Date? = nil) -> Notice {
        var bodyFormatter = formatter()
        bodyFormatter.now = delivery ?? bodyFormatter.now
        let since = start.map { bodyFormatter.timeInSentence($0) }
        return Notice(
            identifier: Self.identifier,
            category: Self.identifier,
            title: String(localized: "Resume Recording?", comment: "The title of the notification that reminds the user that recording is paused."),
            body: since.map {
                String(localized: "\(LocalizedText.appName) has not recorded anything on this Mac since \($0).", comment: "The notification that reminds the user that recording is paused. The placeholder is when it was paused: a time, such as 2:14 PM, or a day and a time, such as yesterday at 9:05 PM. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
            } ?? String(localized: "\(LocalizedText.appName) has not recorded anything on this Mac.", comment: "The notification that reminds the user that recording is paused, when it is not known since when. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."),
            actions: [.init(choice: Self.resumeChoice, title: Self.resumeRecordingTitle), .init(choice: Self.remindLaterChoice, title: Self.remindLaterTitle)],
            playsSound: true,
            alert: { [pausedSince, formatter] in
                let since = await pausedSince().map { formatter().timeInSentence($0) }
                return Notice.Alert(
                    message: String(localized: "Resume recording?", comment: "The title of the alert that reminds the user that recording is paused."),
                    informativeText: since.map {
                        String(localized: "\(LocalizedText.appName) has been paused since \($0).", comment: "The alert that reminds the user that recording is paused. The placeholder is when it was paused: a time, such as 2:14 PM, or a day and a time, such as yesterday at 9:05 PM. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
                    } ?? String(localized: "\(LocalizedText.appName) has been paused.", comment: "The alert that reminds the user that recording is paused, when it is not known since when. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder."),
                    buttons: [
                        .init(title: String(localized: "Resume", comment: "The button of the alert about paused recording that starts recording again."), role: .default, choice: Self.resumeChoice),
                        .init(title: Self.remindLaterTitle, role: .other, choice: Self.remindLaterChoice),
                        .init(title: String(localized: "Keep Paused", comment: "The button of the alert about paused recording that leaves it paused."), role: .cancel, choice: Self.keepPausedChoice),
                    ]
                )
            },
            // Once recording is resumed, the reminder's sentence is no longer true.
            holds: { [preferences] in !preferences.isRecordingEnabled },
            answer: { [weak self] choice, _ in self?.answer(choice) }
        )
    }

    /// Returns once every setting of the reminder and every request to the user begun so far
    /// has ended.
    func settled() async {
        while let task = work {
            await task.value
            if work == task { work = nil }
        }
    }

    /// Begins `body` once the work begun before it has ended.
    private func perform(_ body: @escaping () async -> Void) {
        let previous = work
        work = Task {
            await previous?.value
            await body()
        }
    }

    private func answer(_ choice: String?) {
        switch choice {
        case Self.resumeChoice: preferences.isRecordingEnabled = true
        case Self.remindLaterChoice where !preferences.isRecordingEnabled: set(replacing: true)
        default: break
        }
    }

    /// Sets the reminder an hour from now, saying since when recording has been paused: the
    /// start of the open pause in the log, or now for a pause the log does not hold yet.
    private func set(replacing: Bool) {
        perform { [self] in
            let present = formatter().now
            let start = await pausedSince() ?? present
            guard !preferences.isRecordingEnabled, preferences.remindsWhenPaused, permissions.isGranted(.notifications) else { return }
            notices.post(notice(pausedSince: start, deliveredAt: present.addingTimeInterval(Self.delay)), after: Self.delay, replacing: replacing)
        }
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
            notices.withdraw(Self.identifier)
            return
        }
        if wasWanted != true {
            if isAllowed {
                // At launch, a reminder set before is left as it is.
                set(replacing: wasWanted != nil)
            } else {
                // Shown only while the user has not decided. The answer comes back here as a
                // change of the permissions.
                perform { [permissions] in await permissions.ask(.notifications) }
            }
        } else if isAllowed, !wasAllowed {
            set(replacing: false)
        }
    }
}
