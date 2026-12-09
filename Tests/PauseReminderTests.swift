import AppKit
import Testing
@testable import App

/// The reminder that recording is paused: when it is set and when it is taken back.
@MainActor @Suite struct PauseReminderTests {
    @Test func aPauseSetsOneReminderAndResumingTakesItBack() throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        final class Log { var entries: [String] = [] }
        let log = Log()
        let reminder = PauseReminder(preferences: preferences, scheduler: .init(
            set: { delay, replacing in log.entries.append("set \(Int(delay)) \(replacing ? "replacing" : "keeping")") },
            remove: { log.entries.append("remove") }
        ))
        _ = reminder
        // Recording at launch: nothing is set.
        #expect(log.entries == ["remove"])
        log.entries = []

        preferences.isCaptureEnabled = false
        #expect(log.entries == ["set 3600 replacing"])
        // Another change while paused does not set it again.
        preferences.recordsClipboard = false
        #expect(log.entries == ["set 3600 replacing"])
        preferences.isCaptureEnabled = true
        #expect(log.entries == ["set 3600 replacing", "remove"])

        // Turned off, a pause sets nothing.
        log.entries = []
        preferences.remindsWhenPaused = false
        preferences.isCaptureEnabled = false
        #expect(!log.entries.contains { $0.hasPrefix("set") })
    }

    @Test func aPauseThatGoesOnAcrossALaunchKeepsItsReminder() throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PauseReminderTests-\(UUID().uuidString)")))
        preferences.isCaptureEnabled = false
        final class Log { var entries: [String] = [] }
        let log = Log()
        let reminder = PauseReminder(preferences: preferences, scheduler: .init(
            set: { _, replacing in log.entries.append(replacing ? "replace" : "keep") },
            remove: { log.entries.append("remove") }
        ))
        _ = reminder
        #expect(log.entries == ["keep"])
    }
}

/// The setting in Settings, General. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite struct GeneralSettingsPreviewTests {
    @Test func preview() async throws {
        guard PreviewImage.directory != nil else { return }
        let directory = FileManager.default.temporaryDirectory.appending(path: "GeneralSettingsPreviewTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "GeneralSettingsPreviewTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds())
        let pane = GeneralSettingsViewController(services: services, title: "General", symbolName: "gearshape")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(pane.view.fittingSize)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-general-\(name)")
        }
    }
}
