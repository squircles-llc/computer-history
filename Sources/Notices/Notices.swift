import AppKit
import OSLog
import UserNotifications

/// The app's notifications: the only place one is set, taken back and answered, and the only
/// delegate of the notification centre. Each is a `Notice`, from which both the notification
/// and the alert that a click on its body opens are made.
///
/// A click on a notification's body is the notification's default action: the system takes
/// the notification away, tells the delegate, and also opens the app again, which would show
/// the timeline. A notification click never shows the timeline: the alert opens instead, if
/// the notice still holds. The response and the reopen come in an order that is not
/// documented (the response first, 26 ms before the reopen, when it was measured), so what a
/// reopen belongs to is decided by the reopen itself, before anything is drawn: by its sender
/// (`AppleEventSender`), and by a click's response that came within `pairing` before it. Only a
/// reopen whose sender cannot be told waits, for `pairing`, for a click that would take it.
final class Notices: NSObject, UNUserNotificationCenterDelegate {
    /// What notifications are set and taken back with: the system's notification centre, or a
    /// test's own.
    struct Center {
        var setDelegate: (any UNUserNotificationCenterDelegate) -> Void
        var setCategories: (Set<UNNotificationCategory>) -> Void
        /// Sets a notification. With `replacing` false, one with the same identifier that is
        /// set and not yet delivered is left as it is.
        var add: (_ request: UNNotificationRequest, _ replacing: Bool) -> Void
        /// Takes a notification back, set or delivered.
        var remove: (String) -> Void
    }

    /// How an alert is run in front and closed: `Foreground`, or a test's own.
    struct Alerts {
        var run: (NSAlert) -> NSApplication.ModalResponse
        var abort: (NSAlert) -> Void
    }

    /// The longest time between a click's response and the reopen that belongs to it.
    static let pairing: TimeInterval = 1

    private let center: Center
    private let alerts: Alerts
    private let clock: () -> Date
    /// The notices that may be answered, by identifier. A notice withdrawn is no longer here,
    /// so that a late answer to it is refused.
    private var notices: [String: Notice] = [:]
    /// The notices withdrawn since launch and not set again.
    private var withdrawn: Set<String> = []
    /// What the categories set with the notification centre hold, by identifier.
    private var categories: [String: (actions: [Notice.Action], reportsClosing: Bool)] = [:]
    /// Clicks on notices not known yet: a click on a notification can start the app, and
    /// the response comes before the notice's owner has made it.
    private var waitingClicks: [String] = []
    /// The alert that runs, with its notice's identifier.
    private var openAlert: (identifier: String, alert: NSAlert)?
    /// The alerts being opened, from the click to the answer, by the order they were asked for.
    private var openings: [Int: Task<Void, Never>] = [:]
    private var nextOpening = 0
    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var lastClick: Date?
    /// What a reopen whose sender cannot be told opens, once `pairing` has passed without a click.
    private var waitingReopen: (key: Int, open: @MainActor () -> Void)?
    private var nextReopen = 0
    private let logger = Logger(subsystem: "Notices", category: "Notices")

    /// - Parameters:
    ///   - clock: The time now.
    ///   - after: Calls an action once, after some seconds.
    init(
        center: Center, alerts: Alerts, clock: @escaping () -> Date = Date.init,
        after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { seconds, action in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(action) }
        }
    ) {
        self.center = center
        self.alerts = alerts
        self.clock = clock
        self.after = after
        super.init()
        center.setDelegate(self)
    }

    /// Makes a notice known: its notification's actions, and the answers to it. A notice set
    /// at an earlier launch is answered once it is known again.
    func register(_ notice: Notice) {
        notices[notice.identifier] = notice
        withdrawn.remove(notice.identifier)
        let isNew = categories[notice.category].map { $0.actions != notice.actions || $0.reportsClosing != notice.reportsClosing } ?? true
        if isNew {
            categories[notice.category] = (notice.actions, notice.reportsClosing)
            center.setCategories(Set(categories.map { identifier, category in
                UNNotificationCategory(
                    identifier: identifier, actions: category.actions.map { UNNotificationAction(identifier: $0.choice, title: $0.title) },
                    intentIdentifiers: [], options: category.reportsClosing ? [.customDismissAction] : []
                )
            }))
        }
        if let index = waitingClicks.firstIndex(of: notice.identifier) {
            waitingClicks.remove(at: index)
            clicked(notice.identifier)
        }
    }

    /// Sets the notice's notification, now or after `delay`. With `replacing` false, one that
    /// is set and not yet delivered is left as it is.
    func post(_ notice: Notice, after delay: TimeInterval? = nil, replacing: Bool = true) {
        register(notice)
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.categoryIdentifier = notice.category
        if notice.playsSound { content.sound = .default }
        let trigger = delay.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        let request = UNNotificationRequest(identifier: notice.identifier, content: content, trigger: trigger)
        center.add(request, replacing)
    }

    /// Takes the notice's notification back, and closes its alert if it is open, changing
    /// nothing. An answer to it that comes later is refused.
    func withdraw(_ identifier: String) {
        center.remove(identifier)
        notices[identifier] = nil
        withdrawn.insert(identifier)
        waitingClicks.removeAll { $0 == identifier }
        if let openAlert, openAlert.identifier == identifier { alerts.abort(openAlert.alert) }
    }

    /// What a reopen of the app belongs to.
    enum Reopen: Equatable {
        /// A click on a notification: it opens nothing of its own.
        case click
        /// The user: it opens what a reopen opens, now.
        case user
        /// Not known yet: what it opens is opened once `pairing` has passed without a click.
        case undecided
    }

    /// Decides what a reopen of the app belongs to, from its sender and from a click's response
    /// just before it. For `.undecided`, `open` is called once `pairing` has passed, unless a
    /// click's response comes first and takes the reopen.
    func reopened(by sender: AppleEventSender, open: @escaping @MainActor () -> Void) -> Reopen {
        let now = clock()
        if sender == .notifications {
            lastClick = nil
            return .click
        }
        if let lastClick, now.timeIntervalSince(lastClick) < Self.pairing {
            self.lastClick = nil
            return .click
        }
        guard sender == .unknown else { return .user }
        let key = nextReopen
        nextReopen += 1
        waitingReopen = (key, open)
        after(Self.pairing) { [weak self] in
            guard let self, let waiting = waitingReopen, waiting.key == key else { return }
            waitingReopen = nil
            waiting.open()
        }
        return .undecided
    }

    /// Opens the notice's alert in front, and gives its answer to the notice. It closes by
    /// itself, with no answer, when the notice is withdrawn. A notice that no longer holds
    /// opens none, unless `whenEnded` (the stage, which shows every alert).
    func openAlert(for notice: Notice, whenEnded: Bool = false) {
        guard openAlert == nil else { return }
        let key = nextOpening
        nextOpening += 1
        openings[key] = Task {
            defer { openings[key] = nil }
            let content = await notice.alert()
            // The notice may have ended while the alert was made.
            guard openAlert == nil, whenEnded || notice.holds() else { return }
            let alert = Self.alert(content)
            openAlert = (notice.identifier, alert)
            // The alert's session runs the main run loop until it is answered. Run from a turn
            // of the run loop, not from this task's turn of the main queue, the main queue goes
            // on meanwhile: what the log reads, and the taking back that closes the alert.
            await withCheckedContinuation { (answered: CheckedContinuation<Void, Never>) in
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated {
                        defer { answered.resume() }
                        let response = self.alerts.run(alert)
                        self.openAlert = nil
                        guard let choice = Self.choice(of: response, in: content, isChecked: alert.suppressionButton?.state == .on) else { return }
                        notice.answer(choice, .alert)
                    }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }
    }

    /// Returns once every alert opened so far has been made, run and answered, or not opened.
    func settled() async {
        while let opening = openings.values.first { await opening.value }
    }

    /// The alert for what a notice says.
    static func alert(_ content: Notice.Alert) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = content.message
        alert.informativeText = content.informativeText
        if let icon = content.icon { alert.icon = icon }
        for button in content.buttons {
            let added = alert.addButton(withTitle: button.title)
            if button.role == .cancel { added.keyEquivalent = "\u{1B}" }
        }
        if let checkbox = content.checkbox {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = checkbox
        }
        return alert
    }

    /// The choice an answer of the alert makes; `nil` when it was closed without one.
    static func choice(of response: NSApplication.ModalResponse, in content: Notice.Alert, isChecked: Bool) -> String? {
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard content.buttons.indices.contains(index) else { return nil }
        let button = content.buttons[index]
        return isChecked ? button.choiceWhenChecked ?? button.choice : button.choice
    }

    /// Answers a response of the notification centre, as the delegate does.
    func respond(to identifier: String, action: String) {
        switch action {
        case UNNotificationDefaultActionIdentifier:
            noteClick()
            clicked(identifier)
        case UNNotificationDismissActionIdentifier:
            notices[identifier]?.answer(nil, .notification)
        default:
            // A notice withdrawn no longer holds, and another of its category may stand now.
            guard let notice = notices[identifier] else { return logger.notice("An answer to a notification that no longer holds was refused: \(identifier, privacy: .public)") }
            notice.answer(action, .notification)
        }
    }

    /// A click's response takes the reopen that waits, or else the reopen that comes within
    /// `pairing` after it.
    private func noteClick() {
        if waitingReopen != nil {
            waitingReopen = nil
        } else {
            lastClick = clock()
        }
    }

    private func clicked(_ identifier: String) {
        guard let notice = notices[identifier] else {
            if !withdrawn.contains(identifier) { waitingClicks.append(identifier) }
            return
        }
        guard notice.holds() else { return }
        openAlert(for: notice)
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        let action = response.actionIdentifier
        await MainActor.run { respond(to: identifier, action: action) }
    }

    /// A notification shows as a banner also while the app is in front.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

extension Notices.Center {
    /// A withdrawal has to follow an addition even while the system is
    /// checking the previous deadline or accepting the request.
    final class Changes {
        private var last: [String: (sequence: Int, task: Task<Void, Never>)] = [:]
        private var sequence = 0

        @discardableResult
        func submit(_ identifier: String, _ change: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
            let previous = last[identifier]?.task
            sequence += 1
            let task = Task { [weak self, sequence] in
                await previous?.value
                await change()
                if self?.last[identifier]?.sequence == sequence { self?.last[identifier] = nil }
            }
            last[identifier] = (sequence, task)
            return task
        }
    }

    /// The system's notification centre.
    static var system: Self {
        let changes = Changes()
        return Self(
            setDelegate: { UNUserNotificationCenter.current().delegate = $0 },
            setCategories: { UNUserNotificationCenter.current().setNotificationCategories($0) },
            add: { request, replacing in
                let identifier = request.identifier
                changes.submit(identifier) {
                    let center = UNUserNotificationCenter.current()
                    if !replacing, await center.pendingNotificationRequests().contains(where: { $0.identifier == identifier }) { return }
                    do {
                        try await center.add(request)
                    } catch {
                        Logger(subsystem: "Notices", category: "Notices").error("Could not set a notification: \(error.localizedDescription)")
                    }
                }
            },
            remove: { identifier in
                changes.submit(identifier) {
                    let center = UNUserNotificationCenter.current()
                    center.removePendingNotificationRequests(withIdentifiers: [identifier])
                    center.removeDeliveredNotifications(withIdentifiers: [identifier])
                }
            }
        )
    }
}

extension Notices.Alerts {
    /// Alerts brought in front through `Foreground`.
    static func through(_ foreground: Foreground) -> Self {
        Self(run: foreground.runModal, abort: foreground.abort)
    }
}
