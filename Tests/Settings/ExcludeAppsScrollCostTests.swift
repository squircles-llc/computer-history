import AppKit
import Testing
@testable import App

/// What a scroll through the list of apps to exclude costs the main thread, with this Mac's
/// apps and icons: for each frame of a scroll by `EXCLUDE_MEASUREMENT_STEP` points, from the
/// moment the list is read, while the icons are still being drawn: the scroll, AppKit's layout, the display and the commit. Prints
/// the median, the 90th percentile, the largest and the frames over one display refresh at
/// 120 Hz and at 60 Hz. It measures and does not judge, so it runs only when asked. Run it in
/// a Release build.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["EXCLUDE_MEASUREMENT_STEP"] != nil), .liveSystem, .temporaryFolder)
struct ExcludeAppsScrollCostTests {
    private static func milliseconds(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    @Test func aScrollThroughTheList() async throws {
        let step = Double(ProcessInfo.processInfo.environment["EXCLUDE_MEASUREMENT_STEP"] ?? "") ?? 16
        let folder = TemporaryFolder.current.appending(path: "ExcludeCost-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")))
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: .real)
        let services = AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "ExcludeCost-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let pane = ScreenSettingsViewController(services: services, catalog: catalog, title: "Screen", symbolName: "display")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        await pane.applicationsLoaded()
        let table = try #require(pane.view.descendants(ofType: NSTableView.self).first)
        let clip = try #require(table.enclosingScrollView?.contentView)
        var costs: [Double] = []
        var y = 0.0
        // One frame each turn of the main run loop, so the icons drawn meanwhile arrive as they do on screen.
        while y < table.bounds.height - clip.bounds.height {
            y += step
            costs.append(Self.milliseconds {
                clip.scroll(to: NSPoint(x: 0, y: y))
                table.enclosingScrollView?.reflectScrolledClipView(clip)
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                CATransaction.flush()
            })
            try await Task.sleep(for: .milliseconds(8))
        }
        let sorted = costs.sorted()
        print(String(
            format: "EXCLUDE rows %d, %d frames of %.0f pt, median %.2f ms, p90 %.2f, max %.2f, over 8.33 ms: %d, over 16.7 ms: %d",
            table.numberOfRows, costs.count, step, sorted[sorted.count / 2], sorted[sorted.count * 9 / 10], sorted.last ?? 0,
            costs.filter { $0 > 8.33 }.count, costs.filter { $0 > 16.7 }.count
        ))
    }
}
