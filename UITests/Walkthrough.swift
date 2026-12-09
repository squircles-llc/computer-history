import AppKit
import XCTest

/// Shared helpers for tests that drive the app and record what it looks like.
class Walkthrough: XCTestCase {
    @MainActor var app: XCUIApplication { XCUIApplication() }

    /// The library this test's launch of the app records into, made fresh for the test and
    /// removed after it. A Debug build honours `LIBRARY_DIRECTORY` (see `LibraryLocation`).
    private var libraryDirectory: URL?

    @MainActor override func setUp() async throws {
        continueAfterFailure = true
        let directory = FileManager.default.temporaryDirectory.appending(path: "Library-\(UUID().uuidString)", directoryHint: .isDirectory)
        libraryDirectory = directory
        let application = XCUIApplication()
        application.launchEnvironment["LIBRARY_DIRECTORY"] = directory.path(percentEncoded: false)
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
        statusItem.click()
        app.menuItems["Search Computer History…"].firstMatch.click()
        pause(1.5)
    }
}
