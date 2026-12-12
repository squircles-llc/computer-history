import AppKit
import Synchronization
import Testing
@testable import App

/// The list of apps to exclude in the Screen pane: the apps are read and their icons drawn
/// away from the main thread, each once, and a row keeps its layout when its icon arrives.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ExcludeAppsListTests {
    /// A square of one color, `side` pixels.
    nonisolated private static func square(side: Int) -> CGImage? {
        let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return context?.makeImage()
    }

    /// The frames of the views in the rows on screen, by row, in the table's coordinates.
    private func layout(of table: NSTableView) -> [Int: [NSRect]] {
        var frames: [Int: [NSRect]] = [:]
        let visible = table.rows(in: table.visibleRect)
        for row in visible.location..<(visible.location + visible.length) {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
            // An image view's own insides hold the image while it has one; the box is what takes space.
            func collect(_ view: NSView) -> [NSRect] {
                [view.convert(view.bounds, to: table)] + (view is NSImageView ? [] : view.subviews.flatMap(collect))
            }
            frames[row] = collect(cell)
        }
        return frames
    }

    /// Lays the window out and commits what it changed, as the run loop's next turn does. A
    /// table makes the views of its rows after a reload only at that commit, not at a layout.
    private func update(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        CATransaction.flush()
    }

    @Test func aRowKeepsItsLayoutWhenItsIconArrives() async throws {
        let names = (0..<60).map { String(format: "App %02d", $0) }
        let draws = Mutex<(count: [String: Int], onMain: Int)>(([:], 0))
        // Each icon takes a while, as the system's first drawing of an icon does.
        let sources = AppCatalog.Sources(
            installed: { _ in nil }, otherDevices: { _ in nil }, store: { _ in nil },
            folderApplications: { names.map { AppCatalog.FolderApplication(bundleID: "com.example.\($0)", name: $0) } },
            systemIcon: { bundleID, style in
                draws.withLock {
                    $0.count[bundleID, default: 0] += 1
                    if Thread.isMainThread { $0.onMain += 1 }
                }
                Thread.sleep(forTimeInterval: 0.005)
                return Self.square(side: style.pixels)
            }
        )
        let folder = TemporaryFolder.current.appending(path: "ExcludeApps-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")))
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: sources)
        let services = AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "ExcludeAppsListTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let pane = ScreenSettingsViewController(services: services, catalog: catalog, title: "Screen", symbolName: "display")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        await pane.applicationsLoaded()
        let table = try #require(pane.view.descendants(ofType: NSTableView.self).first)
        #expect(table.numberOfRows == names.count)

        // At its first layout, before any icon is drawn, a row has its icon's box at its size.
        update(window)
        let first = layout(of: table)
        #expect(first.count >= 5)
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? ExcludedAppCellView)
        #expect(cell.imageView?.frame.size == NSSize(width: ScreenSettingsViewController.iconPoints, height: ScreenSettingsViewController.iconPoints))

        // Every app's icon is drawn ahead of the scroll, once, and none on the main thread.
        let style = AppCatalog.IconStyle(points: ScreenSettingsViewController.iconPoints, in: table)
        await catalog.settled()
        let drawn = try #require(catalog.drawnIcon(for: "com.example.App 59", style: style))
        #expect(drawn.size == NSSize(width: ScreenSettingsViewController.iconPoints, height: ScreenSettingsViewController.iconPoints))
        #expect(drawn.representations.first?.pixelsWide == style.pixels)
        #expect(draws.withLock { $0.count.count == names.count && $0.count.values.allSatisfy { $0 == 1 } && $0.onMain == 0 })

        update(window)
        #expect(layout(of: table) == first)
        #expect(cell.imageView?.image != nil)

        // Rows scrolled into view come with their icons.
        table.scrollRowToVisible(names.count - 1)
        update(window)
        let last = try #require(table.view(atColumn: 0, row: names.count - 1, makeIfNecessary: false) as? ExcludedAppCellView)
        #expect(last.imageView?.image != nil)
    }
}
