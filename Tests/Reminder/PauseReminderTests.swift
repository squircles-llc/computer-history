import AppKit
import Testing
@testable import App

/// The reminder that recording is paused: when it is set and when it is taken back.
@MainActor @Suite struct PauseReminderTests {
    private func permissions(_ state: @escaping () -> PermissionState = { .allowed }, ask: @escaping (Permission) -> Void = { _ in }) -> PermissionMonitor {
        var system = PermissionSystem.test { _ in true }
        system.state = { $0 == .notifications ? state() : .allowed }
        system.ask = { ask($0) }
        return PermissionMonitor(system: system, workspace: NotificationCenter())
    }

    @Test func aPauseSetsOneReminderAndResumingTakesItBack() throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        final class Log { var entries: [String] = [] }
        let log = Log()
        let reminder = PauseReminder(preferences: preferences, permissions: permissions(), scheduler: .init(
            set: { delay, replacing in log.entries.append("set \(Int(delay)) \(replacing ? "replacing" : "keeping")") },
            remove: { log.entries.append("remove") }
        ))
        _ = reminder
        // Recording at launch: nothing is set.
        #expect(log.entries == ["remove"])
        log.entries = []

        preferences.isRecordingEnabled = false
        #expect(log.entries == ["set 3600 replacing"])
        // Another change while paused does not set it again.
        preferences.recordsClipboard = false
        #expect(log.entries == ["set 3600 replacing"])
        preferences.isRecordingEnabled = true
        #expect(log.entries == ["set 3600 replacing", "remove"])

        // Turned off, a pause sets nothing.
        log.entries = []
        preferences.remindsWhenPaused = false
        preferences.isRecordingEnabled = false
        #expect(!log.entries.contains { $0.hasPrefix("set") })
    }

    @Test func aPauseThatGoesOnAcrossALaunchKeepsItsReminder() throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        preferences.isRecordingEnabled = false
        final class Log { var entries: [String] = [] }
        let log = Log()
        let reminder = PauseReminder(preferences: preferences, permissions: permissions(), scheduler: .init(
            set: { _, replacing in log.entries.append(replacing ? "replace" : "keep") },
            remove: { log.entries.append("remove") }
        ))
        _ = reminder
        #expect(log.entries == ["keep"])
    }

    /// The reminder is a notification: the user is asked through the permission monitor at
    /// the first pause, and a reminder is set only while notifications are allowed.
    @Test(.timeLimit(.minutes(1))) func aReminderIsSetOnlyWhileNotificationsAreAllowed() async throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        final class Log { var entries: [String] = []; var asked: [Permission] = []; var state = PermissionState.notDecided; var answer = PermissionState.refused }
        let log = Log()
        // Answering the request decides.
        let monitor = permissions({ log.state }, ask: { log.asked.append($0); log.state = log.answer })
        let reminder = PauseReminder(preferences: preferences, permissions: monitor, scheduler: .init(
            set: { delay, replacing in log.entries.append("set \(Int(delay)) \(replacing ? "replacing" : "keeping")") },
            remove: { log.entries.append("remove") }
        ))
        _ = reminder
        // Nothing is asked before a pause.
        for _ in 0..<50 { await Task.yield() }
        #expect(log.asked.isEmpty)

        // The first pause asks; the user refuses, and nothing is set.
        preferences.isRecordingEnabled = false
        while log.asked.isEmpty { await Task.yield() }
        while monitor.state(of: .notifications) != .refused { await Task.yield() }
        #expect(log.asked == [.notifications] && !log.entries.contains { $0.hasPrefix("set") })

        // Refused, a later pause neither asks nor sets.
        preferences.isRecordingEnabled = true
        preferences.isRecordingEnabled = false
        for _ in 0..<50 { await Task.yield() }
        #expect(log.asked == [.notifications] && !log.entries.contains { $0.hasPrefix("set") })

        // Allowed in System Settings while paused: the reminder is set then, once.
        log.state = .allowed
        monitor.check()
        monitor.check()
        #expect(log.entries.filter { $0.hasPrefix("set") } == ["set 3600 keeping"])

        // Delivered without being shown is allowed too.
        preferences.isRecordingEnabled = true
        log.state = .limited
        monitor.check()
        log.entries = []
        preferences.isRecordingEnabled = false
        #expect(log.entries == ["set 3600 replacing"])

        // Not decided, and allowed at the request: set once the user answered.
        preferences.isRecordingEnabled = true
        log.state = .notDecided
        log.answer = .allowed
        monitor.check()
        log.entries = []
        preferences.isRecordingEnabled = false
        while log.entries.isEmpty { await Task.yield() }
        #expect(log.asked == [.notifications, .notifications] && log.entries == ["set 3600 keeping"])
    }
}
