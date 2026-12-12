import AppKit
import Testing
@testable import App

/// Settings, Screen: the switch that records, and the lines of Screen and Audio that lead
/// to the pane where apps are excluded.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ScreenSettingsTests {
    private func makeController() async throws -> (controller: SettingsWindowController, preferences: Preferences) {
        let directory = TemporaryFolder.current.appending(path: "ScreenSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ScreenSettingsTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test())
        return (SettingsWindowController(services: services, apps: AppCatalog()), preferences)
    }

    @Test func recordScreenIsTheMenusSwitch() async throws {
        let (controller, preferences) = try await makeController()
        defer { controller.close() }
        controller.open(SettingsDestination(.screen))
        let pane = controller.pageController(.screen)
        #expect(pane.groupViews.map(\.group.id) == ["screen.local", "screen.recording"])
        #expect(pane.rowViews.map(\.row.id) == ["screen.local", "screen.record", "screen.excludedApps"])
        let record = try #require(pane.rowView("screen.record"))
        let toggle = try #require(record.toggle)
        #expect(record.row.title == "Record Screen" && record.noteText == "What is on your screen, the text of its windows, and what you type and click. While this is off, nothing is recorded.")
        #expect(preferences.isRecordingEnabled && toggle.state == .on)
        toggle.performClick(nil)
        #expect(!preferences.isRecordingEnabled && toggle.state == .off)
        // Turned on elsewhere, as from the menu, the switch follows.
        preferences.isRecordingEnabled = true
        #expect(toggle.state == .on)
        #expect(controller.catalog.entries.first { $0.destination.row == "screen.record" }?.title == "Record Screen")
    }

    @Test func screenAndAudioLeadToTheExcludedApps() async throws {
        let (controller, _) = try await makeController()
        defer { controller.close() }
        #expect(controller.catalog.pages.map(\.id).prefix(3) == [.general, .excludedApps, .screen])
        #expect(controller.catalog.page(.excludedApps).title == "Excluded Apps")
        for (page, row, title, note) in [
            (SettingsPage.ID.screen, "screen.excludedApps", "Apps you exclude are left out of screen recordings.", ""),
            (.audio, "audio.excludedApps", "Apps you exclude are left out of audio recordings.", "While one of them uses the microphone, the microphone isn’t recorded."),
        ] {
            controller.open(SettingsDestination(page))
            let line = try #require(controller.pageController(page).rowView(row))
            let button = try #require(line.button)
            #expect(line.row.title == title && line.noteText == note && button.title == "Excluded Apps…")
            // The line says something and leads elsewhere: search finds the pane itself.
            #expect(!controller.catalog.entries.contains { $0.destination.row == row })
            button.performClick(nil)
            #expect(controller.destination == SettingsDestination(.excludedApps) && controller.window?.title == "Excluded Apps")
        }
        // Back leads to where the button was pressed.
        controller.goBack(nil)
        #expect(controller.destination == SettingsDestination(.audio))
        #expect(controller.pageController(.audio).groupViews.first { $0.group.id == "audio.recording" }?.footerLabel == nil)
    }
}
