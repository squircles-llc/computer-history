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
        #expect(preferences.audioRecording == .on)
        #expect(defaults.object(forKey: "isCaptureEnabled") == nil)
        #expect(defaults.object(forKey: "isAudioCaptureEnabled") == nil)
        #expect(preferences.markerShortcut == shortcut)
        #expect(defaults.object(forKey: "starShortcut") == nil)
    }

    /// Audio stored as a yes or no is on until turned off, or off.
    @Test func audioStoredAsYesOrNoKeepsItsValue() throws {
        for (stored, expected) in [(true, AudioRecording.on), (false, .off)] {
            let suite = "PreferencesTests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(stored, forKey: "isAudioRecordingEnabled")
            let preferences = Preferences(defaults: defaults)
            #expect(preferences.audioRecording == expected)
            #expect(defaults.object(forKey: "isAudioRecordingEnabled") == nil)
        }
    }

    /// Without a stored value, recording is on, Audio is off, and its offer is on.
    @Test func recordingIsOnAndAudioOffAtFirst() throws {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.isRecordingEnabled)
        #expect(preferences.audioRecording == .off)
        #expect(preferences.suggestsAudioRecording && preferences.audioNotSuggestedBundleIDs.isEmpty)
    }
}
