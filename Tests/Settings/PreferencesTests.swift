import Foundation
import Testing
@testable import App

/// The settings as they are stored.
@MainActor @Suite(.timeLimit(.minutes(1))) struct PreferencesTests {
    /// A setting stored under its former name keeps the user's value under the present one.
    @Test func settingsStoredUnderFormerNamesKeepTheirValues() throws {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "isCaptureEnabled")
        defaults.set(true, forKey: "isAudioCaptureEnabled")
        let shortcut = Shortcut(keyCode: 1, modifiers: [.command, .shift])
        defaults.set(shortcut.storedValue, forKey: "starShortcut")

        let preferences = Preferences(defaults: defaults)
        #expect(!preferences.isRecordingEnabled)
        #expect(preferences.isAudioRecordingEnabled)
        #expect(defaults.object(forKey: "isCaptureEnabled") == nil)
        #expect(defaults.object(forKey: "isAudioCaptureEnabled") == nil)
        #expect(preferences.markerShortcut == shortcut)
        #expect(defaults.object(forKey: "starShortcut") == nil)
    }

    /// Without a stored value, recording is on and sound is off.
    @Test func recordingIsOnAndSoundOffAtFirst() throws {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.isRecordingEnabled)
        #expect(!preferences.isAudioRecordingEnabled)
    }
}
