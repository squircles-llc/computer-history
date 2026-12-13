import AppKit
import Testing
import UserNotifications
@testable import App

/// The app's notifications: a notice makes its notification and its alert, a click on the
/// body opens the alert and never the timeline, and the alert closes when its notice ends.
@MainActor @Suite(.timeLimit(.minutes(1))) struct NoticesTests {
    @MainActor private final class Owner {
        var answers: [String] = []
        var holds = true

        func notice(_ identifier: String = "test", category: String? = nil, checkbox: String? = "Keep") -> Notice {
            Notice(
                identifier: identifier, category: category ?? identifier, title: "Title", body: "Body",
                actions: [.init(choice: "a", title: "Do A"), .init(choice: "b", title: "Do B")],
                reportsClosing: true,
                alert: {
                    Notice.Alert(message: "Message \(identifier)", informativeText: "Text", checkbox: checkbox, buttons: [
                        .init(title: "A", role: .default, choice: "a", choiceWhenChecked: "b"),
                        .init(title: "Other", role: .other, choice: "other"),
                        .init(title: "Not Now", role: .cancel, choice: "none"),
                    ])
                },
                holds: { self.holds },
                answer: { choice, place in self.answers.append("\(choice ?? "closed") \(place.rawValue)") }
            )
        }
    }

    @Test func theNotificationCenterLetsItsTestAndAlertsGo() async {
        weak var recorder: TestNotices?
        do {
            let test = TestNotices()
            recorder = test
            test.notices.post(Owner().notice())
            test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
            await test.settle()
            #expect(test.alerts.count == 1)
        }
        #expect(recorder == nil)
    }

    @Test func aNoticeMakesItsNotificationAndItsAlertFromOneValue() async throws {
        let test = TestNotices()
        let owner = Owner()
        test.notices.post(owner.notice(), after: 60)
        let request = try #require(test.set["test"])
        #expect(request.content.title == "Title" && request.content.body == "Body" && request.content.categoryIdentifier == "test")
        #expect((request.trigger as? UNTimeIntervalNotificationTrigger)?.timeInterval == 60)
        #expect(test.actionTitles(of: "test") == ["Do A", "Do B"])
        #expect(test.categories.first?.options.contains(.customDismissAction) == true)

        // The actions answer on their own; closing is reported.
        test.notices.respond(to: "test", action: "b")
        test.notices.respond(to: "test", action: UNNotificationDismissActionIdentifier)
        #expect(owner.answers == ["b notification", "closed notification"])

        // The alert: its words, its buttons in order, Escape on the last, and its checkbox.
        let alert = Notices.alert(await owner.notice().alert())
        #expect(alert.messageText == "Message test" && alert.informativeText == "Text")
        #expect(alert.buttons.map(\.title) == ["A", "Other", "Not Now"])
        #expect(alert.buttons.first?.keyEquivalent == "\r" && alert.buttons.last?.keyEquivalent == "\u{1B}")
        #expect(alert.showsSuppressionButton && alert.suppressionButton?.title == "Keep")
    }

    /// A click on the body opens the alert; its buttons answer, the checkbox changing the first.
    @Test func aClickOpensTheAlertWhoseButtonsAnswer() async {
        let test = TestNotices()
        let owner = Owner()
        test.notices.post(owner.notice())
        for (index, checked, expected) in [(0, false, "a alert"), (0, true, "b alert"), (1, false, "other alert"), (2, true, "none alert")] {
            owner.answers = []
            test.answerAlert = { alert in
                alert.suppressionButton?.state = checked ? .on : .off
                return index
            }
            test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
            await test.settle()
            #expect(owner.answers == [expected])
        }
    }

    /// A click on a notice that no longer holds opens nothing.
    @Test func aNoticeThatEndedOpensNoAlert() async {
        let test = TestNotices()
        let owner = Owner()
        test.notices.post(owner.notice())
        owner.holds = false
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(test.alerts.isEmpty && owner.answers.isEmpty)
    }

    /// The alert closes by itself, changing nothing, when its notice is withdrawn while it is open.
    @Test func theAlertClosesWhenItsNoticeIsWithdrawn() async {
        let test = TestNotices()
        let owner = Owner()
        test.notices.post(owner.notice())
        test.whileAlertRuns = { [weak test] _ in test?.notices.withdraw("test") }
        test.answerAlert = { _ in 0 }
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(test.entries.suffix(3) == ["alert Message test", "remove test", "abort"])
        #expect(owner.answers.isEmpty)
    }

    /// Withdrawing another notice leaves the open alert as it is; two notices stand side by side.
    @Test func twoNoticesStandSideBySide() async {
        let test = TestNotices()
        let first = Owner(), second = Owner()
        test.notices.post(first.notice("first"))
        test.notices.post(second.notice("second"))
        #expect(Set(test.categories.map(\.identifier)) == ["first", "second"])
        test.whileAlertRuns = { [weak test] _ in test?.notices.withdraw("second") }
        test.answerAlert = { _ in 1 }
        test.notices.respond(to: "first", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(first.answers == ["other alert"] && second.answers.isEmpty)
        #expect(!test.entries.contains("abort"))
    }

    /// Notices of one category share its actions, each with its own identifier. One withdrawn
    /// is answered no more: neither its actions, its closing nor a click on it reach its
    /// owner or another notice of the category, and the click does not wait for it to come back.
    @Test func aWithdrawnNoticeIsAnsweredNoMore() async {
        let test = TestNotices()
        let first = Owner(), second = Owner()
        test.notices.post(first.notice("offer.1", category: "offer"))
        test.notices.withdraw("offer.1")
        test.notices.post(second.notice("offer.2", category: "offer"))
        #expect(test.categories.map(\.identifier) == ["offer"])
        #expect(test.set["offer.2"]?.content.categoryIdentifier == "offer")
        test.answerAlert = { _ in 0 }
        for action in ["a", UNNotificationDismissActionIdentifier, UNNotificationDefaultActionIdentifier] {
            test.notices.respond(to: "offer.1", action: action)
        }
        await test.settle()
        #expect(first.answers.isEmpty && second.answers.isEmpty && test.alerts.isEmpty)
        // Set again, it is answered again, and the click on it before did not wait for it.
        test.notices.post(first.notice("offer.1", category: "offer"))
        await test.settle()
        #expect(test.alerts.isEmpty)
        test.notices.respond(to: "offer.1", action: "b")
        test.notices.respond(to: "offer.2", action: "a")
        #expect(first.answers == ["b notification"] && second.answers == ["a notification"])
    }

    /// A reopen sent by the notification daemon belongs to a click, whichever comes first: it
    /// opens nothing, and the click opens the alert. One sent by another program is the user's.
    @Test func aReopenIsDecidedByItsSender() async {
        let test = TestNotices()
        let owner = Owner()
        var opened = 0
        test.notices.post(owner.notice())
        // The reopen first.
        #expect(test.notices.reopened(by: .notifications) { opened += 1 } == .click)
        test.clock += 0.026
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(test.alerts.count == 1)
        // The response first.
        test.clock += 5
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        test.clock += 0.026
        #expect(test.notices.reopened(by: .notifications) { opened += 1 } == .click)
        await test.settle()
        #expect(test.alerts.count == 2)
        // The Dock, the Finder, `open`: the user's, at once.
        test.clock += 5
        #expect(test.notices.reopened(by: .other) { opened += 1 } == .user)
        test.pass(5)
        #expect(opened == 0)
    }

    /// The response first, then a reopen from another sender within the pairing, as measured:
    /// the reopen is the click's. A reopen long after a click is the user's.
    @Test func aReopenJustAfterAClickOpensNothing() async {
        let test = TestNotices()
        let owner = Owner()
        test.notices.post(owner.notice())
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        test.clock += 0.026
        #expect(test.notices.reopened(by: .other) {} == .click)
        await test.settle()
        #expect(test.alerts.count == 1)
        // The reopen is used up: the next one is the user's.
        test.clock += 0.1
        #expect(test.notices.reopened(by: .other) {} == .user)
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        test.clock += 5
        #expect(test.notices.reopened(by: .other) {} == .user)
    }

    /// A reopen whose sender cannot be told shows nothing until the pairing has passed: a
    /// click's response in that time takes it, and nothing of the reopen is ever drawn.
    @Test func aReopenOfUnknownSenderWaitsForAClick() async {
        let test = TestNotices()
        let owner = Owner()
        var opened = 0
        test.notices.post(owner.notice())
        #expect(test.notices.reopened(by: .unknown) { opened += 1 } == .undecided)
        test.pass(0.026)
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        test.pass(Notices.pairing)
        await test.settle()
        #expect(opened == 0 && test.alerts.count == 1)
        // With no click, it opens once the pairing has passed, once.
        test.pass(5)
        #expect(test.notices.reopened(by: .unknown) { opened += 1 } == .undecided)
        test.pass(Notices.pairing / 2)
        #expect(opened == 0)
        test.pass(Notices.pairing)
        test.pass(Notices.pairing)
        #expect(opened == 1)
    }

    /// The sender is the process that asked Launch Services for the reopen; the notification
    /// daemon is told by its executable.
    @Test func theSenderIsToldByItsExecutable() {
        #expect(AppleEventSender(executable: "/usr/sbin/usernoted") == .notifications)
        #expect(AppleEventSender(executable: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock") == .dock)
        #expect(AppleEventSender(executable: "/usr/bin/osascript") == .other)
        #expect(AppleEventSender(executable: nil) == .unknown)
        #expect(AppleEventSender(nil) == .unknown)
        // A running process is told by its executable; this one is not the daemon.
        #expect(AppleEventSender(pid: ProcessInfo.processInfo.processIdentifier) == .other)
        #expect(AppleEventSender(pid: 0) == .unknown)
    }

    /// A click that started the app comes before the notice is made again; it opens the alert
    /// once the notice is known.
    @Test func aClickBeforeTheNoticeIsKnownWaitsForIt() async {
        let test = TestNotices()
        let owner = Owner()
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(test.alerts.isEmpty)
        test.notices.register(owner.notice())
        await test.settle()
        #expect(test.alerts.count == 1)
    }

    /// Return presses the default button, the first, and Escape the last, which does nothing.
    @Test func theAlertsKeysAreReturnAndEscape() {
        let alert = Notices.alert(Notice.Alert(message: "Message", informativeText: "Text", checkbox: "Keep", buttons: [
            .init(title: "A", role: .default, choice: "a"),
            .init(title: "Other", role: .other, choice: "other"),
            .init(title: "Not Now", role: .cancel, choice: "none"),
        ]))
        alert.layout()
        #expect(alert.buttons.map(\.keyEquivalent) == ["\r", "", "\u{1B}"])
        #expect(alert.window.defaultButtonCell === alert.buttons[0].cell)
    }
}
