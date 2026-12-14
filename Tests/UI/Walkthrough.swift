import AppKit
import XCTest

/// Shared helpers for tests that drive the app and record what it looks like.
class Walkthrough: XCTestCase {
    @MainActor var app: XCUIApplication { XCUIApplication() }

    /// When set, the Debug app uses isolated preferences and these permission states.
    /// Unspecified permissions are allowed. No system requests are shown.
    var permissions: String? { nil }
    /// Adds one generated frame to the disposable library of a search walkthrough.
    var includesMarkedFrame: Bool { false }

    /// The empty library this test launches the app with, made fresh for the test and
    /// removed after it. A Debug build honours `LIBRARY_DIRECTORY` (see `LibraryLocation`).
    private var libraryDirectory: URL?

    @MainActor override func setUp() async throws {
        continueAfterFailure = true
        let directory = FileManager.default.temporaryDirectory.appending(path: "Library-\(UUID().uuidString)", directoryHint: .isDirectory)
        libraryDirectory = directory
        launchedApplication().launch()
    }

    /// The app as a test launches it: owned by the test's process, into this test's library,
    /// and without adding to Metal's record of shader archives, which nothing empties while it
    /// is in use (`Documentation/Lessons.md`, "Metal's record of shader archives").
    @MainActor private func launchedApplication() -> XCUIApplication {
        let application = XCUIApplication()
        application.launchEnvironment["LIBRARY_DIRECTORY"] = libraryDirectory?.path(percentEncoded: false)
        application.launchEnvironment["MTL_DISABLE_UPGRADER_DAEMON"] = "1"
        // A Debug build runs only for a process that owns its launch, and ends with it.
        application.launchArguments = ["-launchOwner", String(ProcessInfo.processInfo.processIdentifier)]
        // The tests find controls by their English titles, the app's own and AppKit's ("Search",
        // "Settings…"), so the app runs in English on a Mac in any language: the argument
        // domain's languages stand in for the user's, as for the appearance below.
        application.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if let permissions { application.launchArguments += ["-stagePermissions", permissions] }
        if includesMarkedFrame { application.launchEnvironment["WALKTHROUGH_MARKED_FRAME"] = "1" }
        return application
    }

    /// Launches the app again into the same library, in the given appearance: the argument
    /// domain's `AppleInterfaceStyle` stands in for the system's, so the Mac's own setting is
    /// left as it is.
    @MainActor func relaunch(dark: Bool) {
        let application = launchedApplication()
        application.launchArguments += ["-AppleInterfaceStyle", dark ? "Dark" : "Light"]
        application.launch()
    }

    @MainActor override func tearDown() async throws {
        app.terminate()
        if let libraryDirectory { try? FileManager.default.removeItem(at: libraryDirectory) }
    }

    /// Attaches a picture of the main screen to the test result under `name`.
    /// Export with `xcrun xcresulttool export attachments`.
    @MainActor func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    @MainActor var statusItem: XCUIElement { app.statusItems.firstMatch }

    /// A point on the main screen, for parts of the interface that are drawn rather than
    /// built from controls (the timeline strip, the recorded frame).
    @MainActor func screenPoint(x: CGFloat, y: CGFloat) -> XCUICoordinate {
        let origin = statusItem.frame.origin
        return statusItem.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x - origin.x, dy: y - origin.y))
    }

    /// The main screen's size in points, the unit `screenPoint(x:y:)` takes.
    @MainActor var screenSize: CGSize { NSScreen.screens[0].frame.size }

    @MainActor func openTimeline() {
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        statusItem.click()
        statusItem.menuItems["Search Computer History Debug…"].firstMatch.click()
        XCTAssertTrue(app.buttons["More"].firstMatch.waitForExistence(timeout: 5))
    }
}
