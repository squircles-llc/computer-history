import AppKit
import Testing
@testable import App

/// The system never answers about an app, as for a bundle on a volume that does not answer: the app
/// still starts, records the screen, and opens the timeline.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct HangingSystemTests {
    @Test func startCaptureAndTheTimelineGoOnWhileTheSystemNeverAnswersAboutAnApp() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let hang: @Sendable () -> Void = {
            gate.wait()
            gate.signal()
        }
        let now = Date()
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        try await library.insert(frontWindow(
            id: 1, bundleID: "com.example.stuck", appName: "Stuck", windowTitle: nil, url: nil, displayID: 1,
            startDate: now.addingTimeInterval(-120), endDate: now.addingTimeInterval(-60)
        ))
        var system = SystemSources.test()
        system.screen.displays = { _ in [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }] }
        system.applications.installed = { _ in hang(); return nil }
        system.applications.otherDevices = { _ in hang(); return nil }
        system.applications.systemIcon = { _, _ in hang(); return nil }
        let counterparts = AppCounterparts(
            defaults: try #require(UserDefaults(suiteName: "HangingSystemTests-\(UUID().uuidString)")), read: { _ in hang(); return [] }
        )
        let activity = system.activity
        system.activity = {
            var sources = activity()
            sources.counterparts = counterparts.counterparts(of:)
            return sources
        }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "HangingSystemTests-\(UUID().uuidString)")))
        // Capture asks about the excluded apps' counterparts as it starts.
        preferences.excludedBundleIDs = ["com.example.stuck"]
        let started = ContinuousClock.now
        // Which step took the time, if the whole takes too long.
        func step(_ name: String) { print("HangingSystemTests: \(name) after \(ContinuousClock.now - started)") }

        // As the app starts.
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        step("services made")
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: system.applications)
        step("catalog restored")
        services.activity.start()
        await services.activity.settle()
        step("activity settled")
        await services.capture.restart(after: .zero).value
        step("capture started")
        #expect(services.capture.state == .capturing)
        await services.capture.sealForViewing()
        #expect(try await library.identifierSeeds().frame == 1)

        // The timeline opens, with the app shown as the library knows it.
        let controller = TimelineViewController(
            services: services, toasts: ToastPresenter(motion: .test, display: { nil }, orderIn: { _ in }), wallTime: { Date() }
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.view.layoutSubtreeIfNeeded()
        defer {
            controller.willClose(animated: true)
            window.contentView = NSView()
            window.close()
        }
        for track in Self.views(in: controller.view).compactMap({ $0 as? TimelineTrackView }) { track.catalog = catalog }
        step("timeline made")
        await controller.prepare(on: nil, opening: .moment(now.addingTimeInterval(-90)))
        step("timeline prepared")
        #expect(catalog.name(for: "com.example.stuck") == "Stuck")
        #expect(ContinuousClock.now - started < .seconds(15))
        try await library.close()
    }

    private static func views(in view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(views(in:))
    }
}
