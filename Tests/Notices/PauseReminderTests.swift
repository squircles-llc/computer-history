import AppKit
import Testing
import UserNotifications
@testable import App

/// The reminder that recording is paused: when it is set and when it is taken back.
@MainActor @Suite struct PauseReminderTests {
    private func permissions(_ state: @escaping () -> PermissionState = { .allowed }, ask: @escaping (Permission) -> Void = { _ in }) -> PermissionMonitor {
        var system = PermissionSystem.test { _ in true }
        system.state = { $0 == .notifications ? state() : .allowed }
        system.ask = { ask($0) }
        return PermissionMonitor(system: system, workspace: NotificationCenter())
    }

    @Test func aPauseSetsOneReminderAndResumingTakesItBack() async throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        let log = TestNotices()
        let reminder = PauseReminder(preferences: preferences, permissions: permissions(), notices: log.notices, pausedSince: { nil })
        _ = reminder
        // Recording at launch: nothing is set.
        await log.settle()
        #expect(log.entries == ["remove pauseReminder"])
        log.entries = []

        preferences.isRecordingEnabled = false
        await log.settle()
        #expect(log.entries == ["set pauseReminder 3600 replacing"])
        // Another change while paused does not set it again.
        preferences.recordsClipboard = false
        await log.settle()
        #expect(log.entries == ["set pauseReminder 3600 replacing"])
        preferences.isRecordingEnabled = true
        await log.settle()
        #expect(log.entries == ["set pauseReminder 3600 replacing", "remove pauseReminder"])

        // Turned off, a pause sets nothing.
        log.entries = []
        preferences.remindsWhenPaused = false
        preferences.isRecordingEnabled = false
        #expect(!log.entries.contains { $0.hasPrefix("set ") })
    }

    @Test(.timeLimit(.minutes(1))) func aPauseThatGoesOnAcrossALaunchKeepsItsReminder() async throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        preferences.isRecordingEnabled = false
        let log = TestNotices()
        let reminder = PauseReminder(preferences: preferences, permissions: permissions(), notices: log.notices, pausedSince: { nil })
        _ = reminder
        while log.entries.isEmpty { await Task.yield() }
        #expect(log.entries == ["set pauseReminder 3600 keeping"])
    }

    /// The reminder is a notification: the user is asked through the permission monitor at
    /// the first pause, and a reminder is set only while notifications are allowed.
    @Test(.timeLimit(.minutes(1))) func aReminderIsSetOnlyWhileNotificationsAreAllowed() async throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        final class Log { var asked: [Permission] = []; var state = PermissionState.notDecided; var answer = PermissionState.refused }
        let log = Log()
        let notices = TestNotices()
        // Answering the request decides.
        let monitor = permissions({ log.state }, ask: { log.asked.append($0); log.state = log.answer })
        let reminder = PauseReminder(preferences: preferences, permissions: monitor, notices: notices.notices, pausedSince: { nil })
        _ = reminder
        // Nothing is asked before a pause.
        for _ in 0..<50 { await Task.yield() }
        #expect(log.asked.isEmpty)

        // The first pause asks; the user refuses, and nothing is set.
        preferences.isRecordingEnabled = false
        while log.asked.isEmpty { await Task.yield() }
        while monitor.state(of: .notifications) != .refused { await Task.yield() }
        #expect(log.asked == [.notifications] && !notices.entries.contains { $0.hasPrefix("set ") })

        // Refused, a later pause neither asks nor sets.
        preferences.isRecordingEnabled = true
        preferences.isRecordingEnabled = false
        for _ in 0..<50 { await Task.yield() }
        #expect(log.asked == [.notifications] && !notices.entries.contains { $0.hasPrefix("set ") })

        // Allowed in System Settings while paused: the reminder is set then, once.
        log.state = .allowed
        monitor.check()
        monitor.check()
        while !notices.entries.contains(where: { $0.hasPrefix("set ") }) { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        await notices.settle()
        #expect(notices.entries.filter { $0.hasPrefix("set ") } == ["set pauseReminder 3600 keeping"])

        // Delivered without being shown is allowed too.
        preferences.isRecordingEnabled = true
        log.state = .limited
        monitor.check()
        notices.entries = []
        preferences.isRecordingEnabled = false
        await notices.settle()
        #expect(notices.entries == ["set pauseReminder 3600 replacing"])

        // Not decided, and allowed at the request: set once the user answered.
        preferences.isRecordingEnabled = true
        log.state = .notDecided
        log.answer = .allowed
        monitor.check()
        notices.entries = []
        preferences.isRecordingEnabled = false
        while notices.entries.isEmpty { await Task.yield() }
        #expect(log.asked == [.notifications, .notifications] && notices.entries == ["set pauseReminder 3600 keeping"])
    }
}

extension PauseReminderTests {
    /// The notification's two actions, and the alert a click opens with the time of the pause.
    @Test func theReminderOffersToResumeOrToRemindAgain() async throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        let test = TestNotices()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 15, minute: 30)))
        let paused = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 14, minute: 14)))
        let reminder = PauseReminder(
            preferences: preferences, permissions: permissions(), notices: test.notices, pausedSince: { paused },
            formatter: { MomentFormatter(now: now, calendar: calendar, locale: Locale(identifier: "en_US")) }
        )
        preferences.isRecordingEnabled = false
        while test.set[PauseReminder.identifier] == nil { await Task.yield() }
        #expect(test.actionTitles(of: PauseReminder.identifier) == ["Resume Recording", "Remind Me in an Hour"])
        #expect(test.set[PauseReminder.identifier]?.content.title == "Resume Recording?")
        #expect(test.set[PauseReminder.identifier]?.content.body == "Computer History has not recorded anything on this Mac since 2:14\u{202F}PM.")

        // The alert: Resume first, Keep Paused last.
        let content = await reminder.notice().alert()
        #expect(content.message == "Resume recording?")
        #expect(content.informativeText == "Computer History has been paused since 2:14\u{202F}PM.")
        #expect(content.buttons.map(\.title) == ["Resume", "Remind Me in an Hour", "Keep Paused"])

        // "Remind Me in an Hour" sets it again; "Keep Paused" changes nothing; "Resume" resumes.
        test.entries = []
        test.answerAlert = { _ in 1 }
        test.notices.respond(to: PauseReminder.identifier, action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        while test.entries.count < 2 { await Task.yield() }
        #expect(test.entries == ["alert Resume recording?", "set pauseReminder 3600 replacing"])
        test.answerAlert = { _ in 2 }
        test.notices.respond(to: PauseReminder.identifier, action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(!preferences.isRecordingEnabled)
        test.notices.respond(to: PauseReminder.identifier, action: PauseReminder.resumeChoice)
        #expect(preferences.isRecordingEnabled)

        // Resumed already, a click opens nothing.
        test.alerts = []
        test.notices.respond(to: PauseReminder.identifier, action: UNNotificationDefaultActionIdentifier)
        await test.settle()
        #expect(test.alerts.isEmpty)
    }

    /// The notification says since when recording has been paused, with the day whenever it is
    /// not the day the notification is delivered on: today, yesterday, earlier this week, older.
    @Test func theReminderSaysSinceWhenWithTheDayOfDelivery() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 12, year: Int = 2026) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
        }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        let reminder = PauseReminder(
            preferences: preferences, permissions: permissions(), notices: TestNotices().notices, pausedSince: { nil },
            formatter: { MomentFormatter(now: Date(), calendar: calendar, locale: Locale(identifier: "en_US")) }
        )
        let delivery = try date(11, 15, 30)
        func body(_ start: Date) -> String { reminder.notice(pausedSince: start, deliveredAt: delivery).body }
        let words = "Computer History has not recorded anything on this Mac since"
        #expect(body(try date(11, 14, 14)) == "\(words) 2:14\u{202F}PM.")
        #expect(body(try date(10, 14, 14)) == "\(words) yesterday at 2:14\u{202F}PM.")
        #expect(body(try date(7, 14, 14)) == "\(words) Monday 2:14\u{202F}PM.")
        #expect(body(try date(3, 14, 14)) == "\(words) Dec 3 at 2:14\u{202F}PM.")
        #expect(body(try date(3, 14, 14, month: 11, year: 2025)) == "\(words) Nov 3, 2025 at 2:14\u{202F}PM.")
    }

    /// A reminder set before midnight and delivered after it says "yesterday", as it is true
    /// when it is read, though it was written the day before.
    @Test(.timeLimit(.minutes(1))) func aReminderThatCrossesMidnightSaysYesterday() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let paused = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 23, minute: 20)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        let test = TestNotices()
        let reminder = PauseReminder(
            preferences: preferences, permissions: permissions(), notices: test.notices, pausedSince: { paused },
            formatter: { MomentFormatter(now: paused, calendar: calendar, locale: Locale(identifier: "en_US")) }
        )
        preferences.isRecordingEnabled = false
        while test.set[PauseReminder.identifier] == nil { await Task.yield() }
        #expect(test.set[PauseReminder.identifier]?.content.body == "Computer History has not recorded anything on this Mac since yesterday at 11:20\u{202F}PM.")
        _ = reminder
    }
}
