import AppKit
import Testing
@testable import App

/// Settings, General: the switch for the suggestion to record audio, and the apps answered
/// "Don’t Suggest" for, which can be removed.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct AudioSuggestionSettingsTests {
    @Test func theListCanBeEmptiedAndIsDimmedWhileSuggestionsAreOff() async throws {
        let directory = TemporaryFolder.current.appending(path: "AudioSuggestionSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "AudioSuggestionSettingsTests-\(UUID().uuidString)")))
        let services = AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test())
        let (pane, window) = settingsPane(.general, services: services, apps: AppCatalog())
        defer { window.close() }
        await pane.loaded()
        let toggle = try #require(pane.rowView("general.audioSuggestion")?.toggle)
        #expect(toggle.state == .on)
        func listed() -> [String] { pane.rowViews.map(\.row.id).filter { $0.hasPrefix("general.audioNotSuggested.") } }
        // Empty, the list says so and has no button.
        #expect(listed() == ["general.audioNotSuggested.empty"])
        #expect(pane.rowView("general.audioNotSuggested.empty")?.row.title == "No Apps")

        /// Lets the pane read its rows again after a change of the preferences.
        func settle() async {
            await Task.yield()
            await pane.loaded()
        }
        preferences.audioNotSuggestedBundleIDs = ["com.example.b", "com.example.a", "com.example.c"]
        await settle()
        #expect(listed() == ["a", "b", "c", "removeAll"].map { $0 == "removeAll" ? "general.audioNotSuggested.removeAll" : "general.audioNotSuggested.com.example.\($0)" })

        // Remove takes its app out of the list.
        try #require(pane.rowView("general.audioNotSuggested.com.example.a")?.button).performClick(nil)
        await settle()
        #expect(preferences.audioNotSuggestedBundleIDs == ["com.example.b", "com.example.c"])
        #expect(listed().count == 3)

        // Off: the buttons are dimmed, the list kept.
        toggle.performClick(nil)
        await settle()
        #expect(!preferences.suggestsAudioRecording && preferences.audioNotSuggestedBundleIDs.count == 2)
        #expect(pane.rowView("general.audioNotSuggested.com.example.b")?.button?.isEnabled == false)
        #expect(pane.rowView("general.audioNotSuggested.removeAll")?.button?.isEnabled == false)
        toggle.performClick(nil)
        await settle()
        let removeAll = try #require(pane.rowView("general.audioNotSuggested.removeAll")?.button)
        #expect(removeAll.isEnabled && removeAll.accessibilityLabel() == "Remove All")
        removeAll.performClick(nil)
        await settle()
        #expect(preferences.audioNotSuggestedBundleIDs.isEmpty && listed() == ["general.audioNotSuggested.empty"])
    }
}
