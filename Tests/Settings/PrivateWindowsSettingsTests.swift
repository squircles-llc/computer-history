import AppKit
import Synchronization
import Testing
@testable import App

/// The private browsing settings in Settings, General.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct PrivateWindowsSettingsTests {
    nonisolated private static let chrome = "com.google.Chrome"

    /// What Chrome answers.
    private final class Answer: Sendable {
        let value = Mutex<Result<BrowserScripting.Windows, BrowserScripting.Failure>>(.failure(.notAllowed(.refused)))
    }

    /// A Mac with Chrome running, which answers as `answer` says.
    private static func privateWindows(answer: Answer) -> PrivateWindows {
        PrivateWindows(sources: PrivateWindows.Sources(
            browser: { $0 == chrome ? PrivateBrowser(name: "Google Chrome", bundleID: $0) : nil },
            webBrowsers: { [chrome] }, processes: { $0.contains(chrome) ? [7: chrome] : [:] },
            windows: { _ in [.init(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600))] },
            scriptedWindows: { _ in answer.value.withLock { $0 } }, control: { _ in .allowed }, existingWindows: { Set($0) }
        ))
    }

    private func services(_ system: SystemSources) async throws -> (AppServices, Preferences) {
        let directory = TemporaryFolder.current.appending(path: "PrivateWindowsSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "PrivateWindowsSettingsTests-\(UUID().uuidString)")))
        return (AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system), preferences)
    }

    /// The switch is on at first, and the judge of private windows follows it at once, both
    /// ways, through the preferences.
    @Test func theSwitchIsOnAtFirstAndTakesEffectAtOnce() async throws {
        let (services, preferences) = try await services(.test())
        #expect(preferences.leavesOutPrivateWindows)
        #expect(services.privateWindows.isOn)
        let (pane, window) = settingsPane(.general, services: services)
        defer { window.close() }
        let toggle = try #require(pane.rowView("general.privateBrowsing")?.toggle)
        #expect(toggle.state == .on)
        toggle.performClick(nil)
        #expect(!preferences.leavesOutPrivateWindows)
        #expect(!services.privateWindows.isOn)
        toggle.performClick(nil)
        #expect(preferences.leavesOutPrivateWindows)
        #expect(services.privateWindows.isOn)
    }

    /// Each browser installed that tells its private windows apart is listed; once it said
    /// whether the app may ask it about its windows, its row says so, and while it may not,
    /// asks for it in System Settings.
    @Test func eachBrowserSaysWhetherTheAppMayAskIt() async throws {
        @MainActor final class Record { var opened = 0 }
        let record = Record()
        let answer = Answer()
        var system = SystemSources.test()
        system.privateWindows = Self.privateWindows(answer: answer)
        system.permissions.openControlSettings = { record.opened += 1 }
        let (services, _) = try await services(system)

        // Before the browser said anything, it is listed with nothing known of it.
        let (pane, window) = settingsPane(.general, services: services)
        defer { window.close() }
        await pane.loaded()
        let unknown = try #require(pane.rowView("general.privateBrowsers.\(Self.chrome)"))
        #expect(unknown.valueText.isEmpty)
        #expect(unknown.actionButtons.allSatisfy { $0.isHidden })

        _ = services.privateWindows.leftOut(of: [.init(id: 1, processID: 7, bundleID: Self.chrome)])
        NotificationCenter.default.post(name: .privateBrowsersDidChange, object: services.privateWindows)
        await pane.loaded()
        let row = try #require(pane.rowView("general.privateBrowsers.\(Self.chrome)"))
        #expect(row.row.title == "Google Chrome")
        #expect(row.valueText == "Not Allowed")
        let allow = try #require(row.actionButtons.first { !$0.isHidden })
        allow.performClick(nil)
        while record.opened == 0 { await Task.yield() }

        answer.value.withLock { $0 = .success(.init(normal: [CGRect(x: 0, y: 0, width: 800, height: 600)], all: [CGRect(x: 0, y: 0, width: 800, height: 600)])) }
        services.privateWindows.controlMayHaveChanged()
        _ = services.privateWindows.leftOut(of: [.init(id: 2, processID: 7, bundleID: Self.chrome)])
        NotificationCenter.default.post(name: .privateBrowsersDidChange, object: services.privateWindows)
        await pane.loaded()
        let allowed = try #require(pane.rowView("general.privateBrowsers.\(Self.chrome)"))
        #expect(allowed.valueText == "Allowed")
        #expect(allowed.actionButtons.allSatisfy { $0.isHidden })
    }
}
