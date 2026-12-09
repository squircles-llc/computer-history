import AppKit
import Testing
@testable import App

/// The permissions the app asks for: how they are named, how a change is noticed, and
/// the pane in Settings that shows them. Images go to the preview folder when one is
/// given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite struct PermissionTests {
    @Test func theNamesAreThoseSystemSettingsShows() {
        let names = Permission.allCases.map(\.settingsName)
        #expect(names.allSatisfy { !$0.isEmpty })
        #expect(Set(names).isDisjoint(with: ["SCREEN_CAPTURE_HEADER", "ACCESSIBILITY", "MICROPHONE", "AUDIO_CAPTURE_HEADER"]))
        // The rename of macOS 27.3, on a Mac that has it.
        if ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)),
           Locale.preferredLanguages.first?.hasPrefix("en") == true {
            #expect(Permission.accessibility.settingsName == "System & App Protection Override")
            #expect(Permission.screenRecording.settingsName == "Screen & System Audio Recording")
            #expect(Permission.microphone.settingsName == "Microphone")
            #expect(Permission.systemAudio.settingsName == "System Audio Recording Only")
        }
    }

    @Test func theLogNamesWhatIsMissing() async {
        let missing = Set(await PermissionStateSource().read().map(\.identifier))
        // The permissions for sound are the sound source's to report, with its reasons.
        #expect(missing == Set(Permission.allCases.filter { !$0.isForSound && !$0.isGranted }.map(\.identifier)))
        #expect(Permission.screenRecording.identifier == "screen" && Permission.accessibility.identifier == "accessibility")
    }

    @Test func aChangeIsAnnouncedOnce() async {
        var granted: Set<Permission> = [.screenRecording, .microphone, .systemAudio]
        let monitor = PermissionMonitor { granted.contains($0) }
        #expect(monitor.missing == [.accessibility])
        @MainActor final class Count { var value = 0 }
        let count = Count()
        var announcements: Int { count.value }
        // Posted on the main thread, where the monitor runs.
        let observer = NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: monitor, queue: nil) { _ in
            MainActor.assumeIsolated { count.value += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        monitor.check()
        #expect(announcements == 0)
        granted.insert(.accessibility)
        monitor.check()
        monitor.check()
        #expect(announcements == 1)
        #expect(monitor.missing.isEmpty)
        granted = []
        monitor.check()
        #expect(announcements == 2)
        #expect(monitor.missing == Set(Permission.allCases))
    }

    @Test func thePaneSaysWhatIsAllowed() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "PermissionTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PermissionTests-\(UUID().uuidString)")))
        for (name, granted) in [("missing", Set<Permission>([.screenRecording, .microphone])), ("allowed", Set(Permission.allCases))] {
            let services = AppServices(
                preferences: preferences, library: library, seeds: try await library.identifierSeeds(),
                permissions: PermissionMonitor { granted.contains($0) }
            )
            let pane = PermissionsSettingsViewController(services: services, title: "Permissions", symbolName: "hand.raised")
            let window = NSWindow(contentViewController: pane)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            pane.viewWillAppear()
            #expect(pane.statuses == Permission.allCases.map { granted.contains($0) ? "Allowed" : "Not Allowed" })
            window.setContentSize(pane.view.fittingSize)
            for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                try PreviewImage.write(pane.view, appearance: appearance, name: "settings-permissions-\(name)-\(appearanceName)")
            }
        }
    }
}
