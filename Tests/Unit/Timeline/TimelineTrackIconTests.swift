import AppKit
import Testing
@testable import App

/// The icons on the timeline's bars are the ones the catalog draws away from the main
/// thread. An icon of the system's own, given to an image view before the system has drawn
/// it, has the view ask for a placeholder while it draws, and the system logs a fault.
/// One at a time: an icon held back holds the one thread the catalog draws on.
@MainActor @Suite(.serialized, .temporaryFolder)
struct TimelineTrackIconTests {
    private static let apps = ["com.apple.finder", "com.apple.Safari", "com.apple.mail", "com.apple.Notes", "com.apple.Terminal", "com.apple.dt.Xcode"]

    /// Where the catalog was asked to draw an icon of the system's: on the main thread or not.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var onMainThread = 0, away = 0
        func record() {
            lock.withLock { if Thread.isMainThread { onMainThread += 1 } else { away += 1 } }
        }
        var counts: (onMainThread: Int, away: Int) { lock.withLock { (onMainThread, away) } }
    }

    /// A catalog in which each app is installed with an icon of its own color, which the
    /// system draws only through `systemIcon`.
    private func makeCatalog(calls: Calls, held: (bundleID: String, until: DispatchSemaphore)? = nil) async throws -> AppCatalog {
        var installed: [String: AppCatalog.SystemApplication] = [:]
        for bundleID in Self.apps {
            installed[bundleID.lowercased()] = AppCatalog.SystemApplication(
                name: bundleID, icon: NSImage(size: NSSize(width: 64, height: 64)), defaultIcon: nil
            )
        }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: AppCatalog.Sources(
            installed: { [installed] in installed[$0.lowercased()] }, otherDevices: { _ in nil }, store: { _ in nil },
            installedApplications: { [] }, runningApplications: { [] }, applicationAt: { _ in nil },
            systemIcon: { bundleID, style in
                calls.record()
                if let held, bundleID.lowercased() == held.bundleID.lowercased() { held.until.wait() }
                let side = style.pixels
                guard let context = CGContext(
                    data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return nil }
                context.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
                return context.makeImage()
            }
        ))
        return catalog
    }

    /// Two hours of five-minute sessions among the six apps, wide enough for each bar to
    /// have its icon.
    private func makeStrip(catalog: AppCatalog) -> (TimelineStripView, TimelineTrackView, NSWindow) {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var windows: [FrontWindowRecord] = []
        for index in 0..<24 {
            let begins = start.addingTimeInterval(Double(index) * 300)
            windows.append(frontWindow(
                id: Int64(index + 1), bundleID: Self.apps[index % Self.apps.count], appName: "App", windowTitle: nil, url: nil,
                displayID: 1, startDate: begins, endDate: begins.addingTimeInterval(300)
            ))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 900, height: 44), motion: .test)
        strip.place(in: window)
        let track = strip.subviews.compactMap { $0 as? TimelineTrackView }[0]
        track.catalog = catalog
        strip.layout = TimelineLayout(windows: windows, now: start.addingTimeInterval(7200))
        strip.pointsPerSecond = 0.5
        strip.playheadOffset = 3600
        return (strip, track, window)
    }

    private func iconViews(in view: NSView) -> [NSImageView] {
        view.subviews.flatMap { subview in
            (subview as? NSImageView).map { $0.isHidden ? [] : [$0] } ?? iconViews(in: subview)
        }
    }

    @Test func theBarsAreMadeWithEveryIconDrawnAwayFromTheMainThread() async throws {
        let calls = Calls()
        let catalog = try await makeCatalog(calls: calls)
        let (_, track, window) = makeStrip(catalog: catalog)
        defer { window.close() }
        await track.barsMade()
        // The bars wait a quarter of a second for their icons. Among many tests the system can
        // take longer, and each icon then appears once it is drawn.
        let style = AppCatalog.IconStyle(points: TimelineTrackView.iconSize, in: track)
        await catalog.settled()
        await catalog.iconsDrawn(for: Self.apps, style: style, within: .seconds(30))
        await track.barsMade()

        let icons = iconViews(in: track)
        #expect(icons.count >= Self.apps.count)
        let drawn = Set(Self.apps.compactMap { catalog.drawnIcon(for: $0, style: style).map(ObjectIdentifier.init) })
        #expect(drawn.count == Self.apps.count)
        for icon in icons {
            let image = try #require(icon.image)
            #expect(drawn.contains(ObjectIdentifier(image)))
        }
        #expect(calls.counts.onMainThread == 0)
        #expect(calls.counts.away >= Self.apps.count)
    }

    @Test func anIconNotYetDrawnIsLeftEmptyAndShownOnceDrawn() async throws {
        let calls = Calls()
        let catalog = try await makeCatalog(calls: calls)
        let (_, track, window) = makeStrip(catalog: catalog)
        defer { window.close() }
        // Laid out without waiting: nothing is drawn yet, so no view has an image.
        track.layoutContentIfNeeded()
        let icons = iconViews(in: track)
        #expect(!icons.isEmpty)
        #expect(icons.allSatisfy { $0.image == nil })

        let style = AppCatalog.IconStyle(points: TimelineTrackView.iconSize, in: track)
        await catalog.iconsDrawn(for: Self.apps, style: style, within: .seconds(60))
        #expect(icons.allSatisfy { $0.image != nil })
    }

    @Test func theBarsAreMadeWithoutAnIconTheSystemIsSlowToGive() async throws {
        let release = DispatchSemaphore(value: 0)
        let slow = Self.apps[0]
        let catalog = try await makeCatalog(calls: Calls(), held: (slow, release))
        let (_, track, window) = makeStrip(catalog: catalog)
        defer { window.close() }
        var released = false
        defer { if !released { release.signal() } }

        let started = ContinuousClock.now
        await track.barsMade()
        #expect(ContinuousClock.now - started < .seconds(5))
        let style = AppCatalog.IconStyle(points: TimelineTrackView.iconSize, in: track)
        let slowIcons = iconViews(in: track).filter { $0.image == nil }
        #expect(!slowIcons.isEmpty)
        #expect(catalog.drawnIcon(for: slow, style: style) == nil)

        // Once the system gives it, the icon appears.
        release.signal()
        released = true
        await catalog.iconsDrawn(for: Self.apps, style: style, within: .seconds(60))
        #expect(slowIcons.allSatisfy { $0.image != nil })
        #expect(iconViews(in: track).allSatisfy { $0.image != nil })
    }
}
