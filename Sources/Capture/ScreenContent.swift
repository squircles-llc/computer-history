import AppKit
import OSLog
import ScreenCaptureKit

/// What the system offers to take images of.
nonisolated enum ScreenContent {
    /// The system answered without an error and without an image.
    struct NoImage: Error {}

    /// Every display, each with the way to take an image of it that leaves out this app's
    /// own windows and the windows of the apps the configuration excludes.
    ///
    /// An image is taken with one call each time. A stream that stays open makes the system
    /// treat the display as shared for as long as it runs, and the system silences every
    /// notification while a display is shared.
    static func displays(for configuration: CaptureConfiguration) async throws -> [CaptureDisplay] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // The app's own windows are always left out, so the timeline never records itself.
        // It is matched by process, not bundle identifier, so another copy is not excluded.
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let excludedApplications = content.applications.filter {
            $0.processID == ownProcessID || configuration.excludedBundleIDs.contains($0.bundleIdentifier)
        }
        if !excludedApplications.contains(where: { $0.processID == ownProcessID }) {
            // ScreenCaptureKit lists an app only once it has a window. The timeline window is
            // created at launch for this reason; without it this app would record itself.
            Logger(subsystem: "Capture", category: "ScreenContent").error("This app is not in the shareable content; its windows will be recorded")
        }
        let menuBarHeights = await menuBarHeights()
        return content.displays.map { display in
            let filter = SCContentFilter(display: display, excludingApplications: excludedApplications, exceptingWindows: [])
            let scale = CGFloat(filter.pointPixelScale)
            let imageConfiguration = SCScreenshotConfiguration()
            imageConfiguration.width = Int(filter.contentRect.width * scale)
            imageConfiguration.height = Int(filter.contentRect.height * scale)
            imageConfiguration.showsCursor = true
            imageConfiguration.dynamicRange = .sdr
            // Said outright: an image is otherwise drawn without the shadows of its windows.
            imageConfiguration.ignoreShadows = false
            // The system only reads the filter, and nothing changes it after this.
            nonisolated(unsafe) let imageFilter = filter
            return CaptureDisplay(
                id: display.displayID, scale: Double(scale), menuBarHeight: Int(((menuBarHeights[display.displayID] ?? 0) * scale).rounded())
            ) {
                let output = try await SCScreenshotManager.captureScreenshot(contentFilter: imageFilter, configuration: imageConfiguration)
                guard let image = output.sdrImage else { throw NoImage() }
                return image
            }
        }
    }

    /// The height of the menu bar on each display, in points; zero where it is hidden.
    @MainActor
    private static func menuBarHeights() -> [CGDirectDisplayID: CGFloat] {
        var heights: [CGDirectDisplayID: CGFloat] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            heights[number.uint32Value] = screen.frame.maxY - screen.visibleFrame.maxY
        }
        return heights
    }
}
