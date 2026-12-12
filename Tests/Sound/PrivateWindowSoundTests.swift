import Foundation
import Synchronization
import Testing
@testable import App

/// The Mac's sound leaves out a browser while it has a private window open, as it leaves out
/// an excluded app.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct PrivateWindowSoundTests {
    /// A tap that keeps what it was asked to leave out.
    final class RecordingTap: SystemSoundInput {
        var leftOut: [Set<String>] = []

        func start(excluding excludedBundleIDs: Set<String>, sink: @escaping AudioDeviceInput.Sink, onChange: @escaping @MainActor () -> Void) throws {
            leftOut.append(excludedBundleIDs)
        }

        func stop() {}

        func exclude(_ excludedBundleIDs: Set<String>) throws {
            leftOut.append(excludedBundleIDs)
        }
    }

    @Test func aBrowserWithAPrivateWindowIsLeftOutOfTheMacsSound() async throws {
        let suite = "PrivateWindowSoundTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.isRecordingEnabled = true
        preferences.audioRecording = .on
        preferences.excludedBundleIDs = ["com.example.secret"]
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let tap = RecordingTap()
        let browsers = Mutex<Set<String>>([])
        var sources = SystemSources.test().sound
        sources.makeSystemSoundInput = { tap }
        sources.privateWindowBrowsers = { browsers.withLock { $0 } }
        let clock = TestClock()
        let controller = AudioCaptureController(
            library: library, preferences: preferences, permissions: PermissionMonitor(system: .test { _ in true }, workspace: NotificationCenter()),
            sources: sources, clock: clock, status: SoundCaptureStatusBox(), onSoundWritten: { _ in }, onStatusChange: {}
        )
        controller.synchronize()
        #expect(tap.leftOut == [["com.example.secret"]])

        // A private window opens: the browser is left out at the next look.
        browsers.withLock { $0 = ["com.google.Chrome"] }
        await clock.advance(by: AudioCaptureController.microphoneCheckInterval)
        while tap.leftOut.last != ["com.example.secret", "com.google.Chrome"] { await Task.yield() }
        #expect(tap.leftOut.last == ["com.example.secret", "com.google.Chrome"])

        // The excluded apps changed: the browser stays left out beside them.
        preferences.excludedBundleIDs = []
        controller.synchronize()
        #expect(tap.leftOut.last == ["com.google.Chrome"])
        await controller.stop()
    }
}
