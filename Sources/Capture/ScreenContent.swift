import AppKit

/// What the system offers to take images of.
nonisolated enum ScreenContent {
    /// The system answered without an error and without an image.
    struct NoImage: Error {}

    /// Every display, each with the way to take an image of it that leaves out this app's
    /// own windows and the windows of the apps the configuration excludes (`WindowImages`).
    static func displays(for configuration: CaptureConfiguration) async throws -> [CaptureDisplay] {
        let windowImages = try WindowImages(excludedBundleIDs: configuration.excludedBundleIDs)
        return await screens().map { screen in
            CaptureDisplay(id: screen.id, scale: screen.scale, menuBarHeight: screen.menuBarHeight) {
                try await windowImages.image(of: CGDisplayBounds(screen.id))
            }
        }
    }

    private struct Screen {
        let id: CGDirectDisplayID
        let scale: Double
        /// The height of the menu bar in pixels; zero where it is hidden.
        let menuBarHeight: Int
    }

    @MainActor
    private static func screens() -> [Screen] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let scale = screen.backingScaleFactor
            return Screen(id: number.uint32Value, scale: scale, menuBarHeight: Int(((screen.frame.maxY - screen.visibleFrame.maxY) * scale).rounded()))
        }
    }
}
