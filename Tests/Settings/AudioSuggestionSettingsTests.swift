import AppKit
import Testing
@testable import App

/// Settings' group for the offer to record audio: the checkbox, and the apps answered "Don’t
/// Suggest" for, which can be removed.
@MainActor @Suite struct AudioSuggestionSettingsTests {
    @Test func theListCanBeEmptiedAndIsDimmedWhileOffersAreOff() throws {
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "AudioSuggestionSettingsTests-\(UUID().uuidString)")))
        let view = AudioSuggestionSettingsView(preferences: preferences)
        #expect(view.checkbox.state == .on && view.bundleIDs.isEmpty)
        #expect(!view.removeButton.isEnabled && !view.removeAllButton.isEnabled)

        preferences.audioNotSuggestedBundleIDs = ["com.example.b", "com.example.a", "com.example.c"]
        #expect(view.bundleIDs.count == 3 && view.tableView.numberOfRows == 3)
        #expect(view.removeAllButton.isEnabled && !view.removeButton.isEnabled)

        // Remove takes the selected rows away; so does the Delete key.
        view.tableView.selectRowIndexes([0], byExtendingSelection: false)
        #expect(view.removeButton.isEnabled)
        let first = view.bundleIDs[0]
        view.removeButton.performClick(nil)
        #expect(preferences.audioNotSuggestedBundleIDs.count == 2 && !preferences.audioNotSuggestedBundleIDs.contains(first))
        view.tableView.selectRowIndexes([0], byExtendingSelection: false)
        let delete = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51
        ))
        view.tableView.keyDown(with: delete)
        #expect(preferences.audioNotSuggestedBundleIDs.count == 1)

        // Off: dimmed, the list kept.
        view.checkbox.performClick(nil)
        #expect(!preferences.suggestsAudioRecording)
        #expect(!view.removeAllButton.isEnabled && !view.tableView.isEnabled && view.bundleIDs.count == 1)
        view.checkbox.performClick(nil)
        view.removeAllButton.performClick(nil)
        #expect(preferences.audioNotSuggestedBundleIDs.isEmpty)
    }
}
