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

        func notice(_ identifier: String = "test", checkbox: String? = "Keep") -> Notice {
            Notice(
                identifier: identifier, title: "Title", body: "Body",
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
        test.whileAlertRuns = { _ in test.notices.withdraw("test") }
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
        test.whileAlertRuns = { _ in test.notices.withdraw("second") }
        test.answerAlert = { _ in 1 }
        test.notices.respond(to: "first", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(first.answers == ["other alert"] && second.answers.isEmpty)
        #expect(!test.entries.contains("abort"))
    }

    /// The response first, then the reopen, as measured: the reopen opens nothing.
    @Test func aReopenAfterAClickOpensNothing() async {
        let test = TestNotices()
        let owner = Owner()
        var closed = 0
        test.notices.onReopenTakenByClick = { closed += 1 }
        test.notices.post(owner.notice())
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        test.clock += 0.026
        #expect(test.notices.reopened())
        await test.settle()
        #expect(test.alerts.count == 1 && closed == 0)
        // The reopen is used up: the next one, from the Dock or Finder, opens the timeline.
        test.clock += 0.1
        #expect(!test.notices.reopened())
        // So does one that comes long after a click.
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        test.clock += 5
        #expect(!test.notices.reopened())
    }

    /// The reopen first, then the response: what the reopen opened is closed, and the alert opens.
    @Test func aClickJustAfterAReopenClosesWhatTheReopenOpened() async {
        let test = TestNotices()
        let owner = Owner()
        var closed = 0
        test.notices.onReopenTakenByClick = { closed += 1 }
        test.notices.post(owner.notice())
        #expect(!test.notices.reopened())
        test.clock += 0.026
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(closed == 1 && test.alerts.count == 1)
        // A click long after a reopen closes nothing.
        test.clock += 5
        #expect(!test.notices.reopened())
        test.clock += 5
        test.notices.respond(to: "test", action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(closed == 1)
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
