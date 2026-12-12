import AppKit
import UserNotifications
@testable import App

/// A notification centre and a way of running alerts that write down what they are asked,
/// in order, and answer as the test says. Nothing reaches the Mac's notification centre or
/// the screen.
@MainActor final class TestNotices {
    var entries: [String] = []
    /// The notifications set, by identifier, as last set.
    var set: [String: UNNotificationRequest] = [:]
    var deadlines: [String: Date] = [:]
    var categories: Set<UNNotificationCategory> = []
    /// The alerts run, as made.
    var alerts: [NSAlert] = []
    /// Answers an alert while it runs: the button pressed, by its index, or `nil` to wait for
    /// the alert to be closed by the app (`.abort`). Run with the alert itself.
    var answerAlert: (NSAlert) -> Int? = { _ in nil }
    /// Called while an alert runs, before it is answered; the test can end its notice here.
    var whileAlertRuns: (NSAlert) -> Void = { _ in }
    var clock = Date(timeIntervalSinceReferenceDate: 0)
    /// The actions set for later, with when they come due; `pass` calls them.
    private var timers: [(at: Date, action: @MainActor () -> Void)] = []
    private var aborted = false

    /// Moves the clock on, calling the actions that come due.
    func pass(_ seconds: TimeInterval) {
        clock += seconds
        let due = timers.filter { $0.at <= clock }
        timers.removeAll { $0.at <= clock }
        due.forEach { $0.action() }
    }

    lazy var notices = Notices(
        center: Notices.Center(
            setDelegate: { _ in },
            setCategories: { self.categories = $0 },
            add: { request, replacing in
                let delay = (request.trigger as? UNTimeIntervalNotificationTrigger).map { "\(Int($0.timeInterval))" } ?? "now"
                self.entries.append("set \(request.identifier) \(delay) \(replacing ? "replacing" : "keeping")")
                guard replacing || self.set[request.identifier] == nil else { return }
                self.set[request.identifier] = request
                self.deadlines[request.identifier] = (request.trigger as? UNTimeIntervalNotificationTrigger).map { self.clock.addingTimeInterval($0.timeInterval) }
            },
            remove: { identifier in
                self.entries.append("remove \(identifier)")
                self.set[identifier] = nil
                self.deadlines[identifier] = nil
            }
        ),
        alerts: Notices.Alerts(
            run: { alert in
                self.alerts.append(alert)
                self.entries.append("alert \(alert.messageText)")
                self.aborted = false
                self.whileAlertRuns(alert)
                if self.aborted { return .abort }
                guard let index = self.answerAlert(alert) else { return .abort }
                return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
            },
            abort: { _ in
                self.entries.append("abort")
                self.aborted = true
            }
        ),
        clock: { self.clock },
        after: { seconds, action in self.timers.append((self.clock + seconds, action)) }
    )

    /// The actions of a notice's notification, by title.
    func actionTitles(of identifier: String) -> [String] {
        categories.first { $0.identifier == identifier }?.actions.map(\.title) ?? []
    }

    /// Waits until the alerts opened so far have run and been answered.
    func settle() async {
        await notices.settled()
    }
}
