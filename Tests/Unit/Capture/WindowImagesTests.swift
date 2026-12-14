import CoreGraphics
import Foundation
import Testing
@testable import App

/// Which windows and parts of notifications appear while apps are excluded.
@Suite(.temporaryFolder) struct WindowImagesTests {
    private let excluded = ExcludedApps(["com.example.vault"], counterparts: { _ in [] })
    private let vault = UUID(), editor = UUID(), unknown = UUID()

    @Test func windowOwnersUseTheReportedAppIdentifier() {
        let apps = ExcludedApps([" com.example.Vault\n"]) { app in
            app == "com.example.Vault" ? [" \tcom.example.phone ", "  "] : []
        }
        func window(_ source: WindowImages.Source?) -> WindowImages.Window {
            WindowImages.Window(id: 1, processID: 2, source: source, layer: 0)
        }
        for app in [" com.EXAMPLE.VAULT ", "\tmaccatalyst.com.example.phone\n"] {
            #expect(!window(.app(app)).isIncluded(excluding: apps))
            #expect(window(.app(app)).isIncluded(excluding: .none))
        }
        #expect(!apps.isExcluded(" com.example.editor "))
        #expect(!apps.isExcluded("com.example.vault.helper"))
        #expect(!apps.isExcluded("com.example.unknown"))
    }

    /// The user names the apps to leave out. A window that names no app is not one of theirs.
    @Test func aWindowWhoseOwnerCannotBeIdentifiedIsRecorded() {
        func source(_ app: String?, _ executable: String? = nil) -> WindowImages.Source? {
            WindowImages.Source.identify(bundleID: app, executable: { executable }, serverPath: "/system/WindowServer")
        }
        for app: String? in [nil, "", " \n\u{a0}"] {
            #expect(source(app) == nil)
            #expect(WindowImages.Window(id: 1, processID: 2, source: source(app), layer: 0).isIncluded(excluding: excluded))
        }
        #expect(WindowImages.Window(id: 1, processID: 2, source: source(nil, "/system/WindowServer"), layer: 0).isIncluded(excluding: excluded))
        #expect(!WindowImages.Window(id: 1, processID: 2, source: source("com.example.vault"), layer: 0).isIncluded(excluding: excluded))
        #expect(!excluded.isExcluded(nil))
        #expect(!excluded.isExcluded(" "))
        #expect(excluded.isExcluded(" com.example.VAULT "))
    }

    /// A process can quit and its number be reused between consecutive images.
    @Test func aProcessNumberNamesAnAppOnlyWithinOneImage() {
        var sources = WindowImages.Sources()
        var lookups = 0
        func capture(_ first: CGWindowID, _ app: String?) -> [CGWindowID] {
            let windows: [[CFString: Any]] = [first, first + 1].map {
                [kCGWindowOwnerPID: pid_t(42), kCGWindowNumber: $0, kCGWindowLayer: 0]
            }
            return sources.includedWindows(in: windows, excluding: excluded, ownProcessID: 1, version: { _ in nil }) { _ in
                lookups += 1
                return app.map(WindowImages.Source.app)
            }.map(\.id)
        }
        #expect(capture(1, "com.example.editor") == [1, 2])
        #expect(capture(3, "com.example.vault").isEmpty)
        #expect(capture(5, nil) == [5, 6])
        #expect(capture(7, "com.example.editor") == [7, 8])
        #expect(lookups == 4)
    }

    @Test func onlyTheSameExecutionCanReuseAnApp() {
        var sources = WindowImages.Sources()
        var lookups = 0
        let windows: [[CFString: Any]] = [[kCGWindowOwnerPID: pid_t(42), kCGWindowNumber: CGWindowID(1), kCGWindowLayer: 0]]
        func shown(version: Int32?, app: String?) -> Bool {
            let included = sources.includedWindows(in: windows, excluding: excluded, ownProcessID: 1, version: { _ in version }) { _ in
                lookups += 1
                return app.map(WindowImages.Source.app)
            }
            return !included.isEmpty
        }

        let editor = "com.example.editor"
        let vault = "com.example.vault"
        #expect(shown(version: 1, app: editor))
        #expect(shown(version: 1, app: editor))
        #expect(lookups == 1)
        #expect(!shown(version: 2, app: vault))
        #expect(shown(version: 3, app: nil))
        #expect(shown(version: 3, app: editor))
        #expect(!shown(version: nil, app: vault))
        #expect(shown(version: nil, app: editor))
        #expect(!shown(version: nil, app: vault))
        #expect(lookups == 7)
    }

    @Test func withoutExclusionsOnlyMenuLevelWindowsNeedIdentification() {
        let menu = Int(CGWindowLevelForKey(.mainMenuWindow))
        let cursor = Int(CGWindowLevelForKey(.cursorWindow))
        func window(_ id: CGWindowID, _ process: pid_t, _ layer: Int) -> [CFString: Any] {
            [kCGWindowNumber: id, kCGWindowOwnerPID: process, kCGWindowLayer: layer]
        }
        let windows = [
            window(6, 1, menu), window(5, 2, cursor), window(4, 3, menu),
            window(3, 4, menu), window(2, 3, menu), window(1, 5, 0)
        ]
        var sources = WindowImages.Sources()
        var lookups: [pid_t] = []
        let shown = sources.includedWindows(in: windows, excluding: .none, ownProcessID: 1, version: { _ in nil }) { pid in
            lookups.append(pid)
            return pid == 3 ? .windowServer : nil
        }
        #expect(lookups == [3, 4])
        #expect(shown.map(\.id) == [4, 3, 2, 1])
        #expect(shown.filter(\.isMenuBar).map(\.id) == [4, 2])
    }

    @Test func onlyTheSystemMenuBarIsIdentifiedWithoutAnApp() {
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        let server = "/system/WindowServer"
        func source(_ executable: String?) -> WindowImages.Source? {
            WindowImages.Source.identify(bundleID: nil, executable: { executable }, serverPath: server)
        }
        var window = WindowImages.Window(id: 1, processID: 2, source: source(server), layer: level)
        #expect(window.isMenuBar)
        window.layer += 1
        #expect(!window.isMenuBar)
        window.layer = level
        window.source = source(nil)
        #expect(!window.isMenuBar)
        window.source = source("/tmp/WindowServer")
        #expect(!window.isMenuBar)
        #expect(window.isIncluded(excluding: excluded))
        window.source = .app("com.example.vault")
        #expect(!window.isIncluded(excluding: excluded))
        window.source = .app("com.example.editor")
        #expect(window.isIncluded(excluding: excluded))
    }

    @Test func menuBarRequiresTheSameAllowedAppAcrossCapture() {
        typealias App = WindowImages.MenuApp
        let allowed = App(processID: 3, bundleID: "com.example.editor")
        let hidden = App(processID: 4, bundleID: "com.example.vault")
        let windows = [
            WindowImages.Window(id: 1, processID: 2, source: .windowServer, layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
            WindowImages.Window(id: 2, processID: 3, source: .app("com.example.editor"), layer: 0)
        ]
        func image(_ before: App?, _ after: App?) -> [CGWindowID] {
            var current = before
            return WindowImages.withMenuBar(windows, excluding: excluded, ownProcessID: 5, menuApp: { current }) {
                current = after
                return $0.map(\.id)
            }
        }
        #expect(image(allowed, allowed) == [1, 2])
        #expect(image(allowed, hidden) == [2])
        #expect(image(hidden, hidden) == [2])
        #expect(image(nil, allowed) == [2])
        #expect(image(allowed, nil) == [2])
        #expect(image(nil, hidden) == [2])
        #expect(image(nil, nil) == [1, 2])
        let unknown = App(processID: 6, bundleID: nil)
        #expect(image(unknown, unknown) == [1, 2])
        #expect(image(unknown, hidden) == [2])
        let recorder = App(processID: 5, bundleID: "com.example.recorder")
        #expect(image(recorder, recorder) == [2])
    }

    private func sender(_ identifier: UUID) -> Set<String> {
        switch identifier {
        case vault: ["COM.EXAMPLE.VAULT"]
        case editor: ["com.example.editor"]
        default: []
        }
    }

    private func banner(_ identifier: UUID?, y: CGFloat) -> NotificationBanner {
        let frame = CGRect(x: 1100, y: y, width: 340, height: 70)
        return NotificationBanner(identifier: identifier, frame: frame, area: frame)
    }

    private func plan(_ before: [NotificationBanner]?, _ after: [NotificationBanner]?) -> WindowImages.NotificationPlan {
        WindowImages.plan(before: before, after: after, excluded: excluded, sender: sender)
    }

    /// While no notification is known to be of an excluded app, the window is in the image
    /// whole, as the window server composed it, whatever else changed. An excluded app's
    /// notification is named so that it is covered.
    @Test func onlyAnExcludedAppsNotificationIsCovered() {
        let banners = [banner(editor, y: 40), banner(vault, y: 120)]
        #expect(plan([banners[0]], [banners[0]]) == .whole)
        #expect(plan([banners[0]], [banners[0], banner(unknown, y: 200)]) == .whole)
        #expect(plan([], []) == .whole)
        #expect(plan(banners, banners) == .covered(hidden: [banners[1].area]))
        #expect(plan([banners[1]], [banners[1]]) == .covered(hidden: [banners[1].area]))
    }

    /// Only a notification known to be of an excluded app is left out. One without a record,
    /// or whose record names no app, is in the image, and so is the whole window when its
    /// tree cannot be read.
    @Test func aNotificationWhoseAppCannotBeToldIsDrawn() {
        #expect(plan(nil, nil) == .whole)
        #expect(plan(nil, [banner(editor, y: 40)]) == .whole)
        let banners = [banner(vault, y: 40), banner(nil, y: 120), banner(unknown, y: 200)]
        #expect(plan(banners, banners) == .covered(hidden: [banners[0].area]))
    }

    /// The tree is read apart from the image. When an excluded app's notification is in
    /// either reading and the readings differ, where it was in the image is not known.
    @Test func anExcludedAppsNotificationThatChangedLeavesTheWindowOut() {
        let allowed = banner(editor, y: 40)
        #expect(plan([allowed], [allowed, banner(vault, y: 120)]) == .leftOut)
        #expect(plan([allowed, banner(vault, y: 120)], [allowed]) == .leftOut)
        #expect(plan([allowed, banner(vault, y: 120)], [allowed, banner(vault, y: 130)]) == .leftOut)
        #expect(plan([banner(vault, y: 120)], nil) == .leftOut)
        #expect(plan(nil, [banner(vault, y: 120)]) == .leftOut)
    }

    /// The app of a notification can become known between the two readings: the
    /// notification is covered all the same.
    @Test func anAppLearnedAfterTheImageHidesItsNotification() {
        let banners = [banner(editor, y: 40), banner(vault, y: 120)]
        var asked = 0
        let plan = WindowImages.plan(before: banners, after: banners, excluded: excluded) { identifier in
            guard identifier == vault else { return sender(identifier) }
            asked += 1
            return asked == 1 ? [] : sender(identifier)
        }
        #expect(plan == .covered(hidden: [banners[1].area]))
    }

    /// A notification is taken to be where its frame says only once the readings have been
    /// the same for the settling time: Notification Center moves them without saying so.
    @Test func notificationsAreSettledOnceTheReadingsStayTheSame() {
        var shown = WindowImages.Shown()
        func isSettled(_ banners: [NotificationBanner]?, at time: ContinuousClock.Instant) -> Bool { shown.isSettled(banners, at: time) }
        let start = ContinuousClock.now, banners = [banner(editor, y: 40), banner(vault, y: 120)]
        #expect(!isSettled(banners, at: start))
        #expect(!isSettled(banners, at: start + .milliseconds(900)))
        #expect(isSettled(banners, at: start + .seconds(1)))
        #expect(!isSettled([banners[0], banner(vault, y: 130)], at: start + .seconds(2)))
        #expect(!isSettled(nil, at: start + .seconds(4)))
        #expect(!isSettled(banners, at: start + .seconds(6)))
        #expect(isSettled(banners, at: start + .seconds(8)))
    }

    /// While every notification shown is of an excluded app, nothing of the window is
    /// wanted, and one image is enough.
    @Test func onlyExcludedAppsNotificationsNeedOneImage() {
        func showsOnlyHidden(_ banners: [NotificationBanner]?) -> Bool {
            WindowImages.showsOnlyHidden(banners, hidden: WindowImages.hidden(banners, excluded: excluded, sender: sender))
        }
        #expect(showsOnlyHidden([banner(vault, y: 40)]))
        #expect(showsOnlyHidden([banner(vault, y: 40), banner(vault, y: 120)]))
        #expect(!showsOnlyHidden([banner(vault, y: 40), banner(editor, y: 120)]))
        #expect(!showsOnlyHidden([banner(vault, y: 40), banner(nil, y: 120)]))
        #expect(!showsOnlyHidden([banner(editor, y: 40)]))
        #expect(!showsOnlyHidden([]))
        #expect(!showsOnlyHidden(nil))
    }

    private static func image(width: Int, height: Int, color: CGColor?) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        if let color {
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try #require(context.makeImage())
    }

    /// The image composed with Notification Center stays as it is everywhere, a shadow
    /// outside a notification's frame too, but from an excluded app's notification's edge,
    /// with the margin, to the side of the screen it slides from, where the image composed
    /// without Notification Center takes its place, at the display's scale with the origin
    /// at the top left.
    @Test(arguments: [false, true]) func onlyAnExcludedAppsNotificationIsCoveredInTheImage(onTheLeft: Bool) throws {
        // A display of 400 × 200 points at 2 pixels a point, placed right of another.
        let bounds = CGRect(x: 1000, y: 0, width: 400, height: 200)
        let whole = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let base = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let x: CGFloat = onTheLeft ? 1040 : 1260
        let allowed = CGRect(x: x, y: 20, width: 100, height: 40), hidden = CGRect(x: x, y: 100, width: 100, height: 40)
        let band = try #require(WindowImages.band(around: hidden, in: bounds))
        let image = try ScreenImage(try #require(WindowImages.cover(whole, with: base, in: [band], bounds: bounds)))
        func isWhole(x: CGFloat, y: CGFloat) -> Bool {
            image.withPixels { pixels in
                let offset = Int(y * 2) * image.bytesPerRow + Int((x - bounds.minX) * 2) * 4
                return pixels[offset + 2] > 200 && pixels[offset] < 50
            }
        }
        #expect(isWhole(x: allowed.midX, y: allowed.midY))
        // Outside the allowed notification's frame, where its shadow is.
        #expect(isWhole(x: allowed.minX - 10, y: allowed.minY - 10))
        #expect(isWhole(x: allowed.midX, y: allowed.maxY + 10))
        #expect(isWhole(x: bounds.midX, y: bounds.maxY - 1))
        #expect(!isWhole(x: hidden.midX, y: hidden.midY))
        #expect(!isWhole(x: hidden.midX, y: hidden.minY - WindowImages.margin + 1))
        #expect(isWhole(x: hidden.midX, y: hidden.minY - WindowImages.margin - 1))
        #expect(!isWhole(x: hidden.midX, y: hidden.maxY + WindowImages.margin - 1))
        #expect(isWhole(x: hidden.midX, y: hidden.maxY + WindowImages.margin + 1))
        // From the edge away from the side to that side of the screen.
        let side = onTheLeft ? bounds.minX + 0.5 : bounds.maxX - 0.5
        #expect(!isWhole(x: side, y: hidden.midY))
        let inner = onTheLeft ? hidden.maxX + WindowImages.margin : hidden.minX - WindowImages.margin
        #expect(!isWhole(x: inner + (onTheLeft ? -1 : 1), y: hidden.midY))
        #expect(isWhole(x: inner + (onTheLeft ? 1 : -1), y: hidden.midY))
    }

    /// A notification on another display covers nothing of this one, and a band that
    /// touches part of a pixel covers the whole pixel.
    @Test func aBandIsThePartOfTheDisplayAndCoversEveryPixelItTouches() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        #expect(WindowImages.band(around: CGRect(x: 600, y: 20, width: 100, height: 40), in: bounds) == nil)
        #expect(WindowImages.band(around: CGRect(x: 250, y: 400, width: 100, height: 40), in: bounds) == nil)
        // One that ends 10 points before the next display: its margin is not a part of that display.
        #expect(WindowImages.band(around: CGRect(x: 290, y: 20, width: 100, height: 40), in: CGRect(x: 400, y: 0, width: 400, height: 200)) == nil)
        // A display left of and above the main one; two notifications whose bands overlap.
        let other = CGRect(x: -400, y: -200, width: 400, height: 200)
        let first = WindowImages.band(around: CGRect(x: -150, y: -180, width: 100, height: 40), in: other)
        #expect(first == CGRect(x: -170, y: -200, width: 170, height: 80))
        #expect(WindowImages.band(around: CGRect(x: -380, y: -130, width: 100, height: 40), in: other) == CGRect(x: -400, y: -150, width: 140, height: 80))
        let whole = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let base = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let band = try #require(WindowImages.band(around: CGRect(x: 250.25, y: 60.25, width: 100, height: 40), in: bounds))
        let image = try ScreenImage(try #require(WindowImages.cover(whole, with: base, in: [band], bounds: bounds)))
        func isBase(x: Int, y: Int) -> Bool { image.withPixels { $0[y * image.bytesPerRow + x * 4] > 200 } }
        // The band starts at 230.25 and 40.25 points: pixel 460 and row 80 are touched, 459 and 79 are not.
        #expect(isBase(x: 460, y: 80))
        #expect(!isBase(x: 459, y: 80))
        #expect(!isBase(x: 460, y: 79))
        #expect(isBase(x: 799, y: 240))
        #expect(!isBase(x: 799, y: 241))
    }

    /// Images of different sizes are not combined.
    @Test func imagesOfDifferentSizesAreNotCombined() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let whole = try Self.image(width: 800, height: 400, color: nil), base = try Self.image(width: 400, height: 200, color: nil)
        #expect(WindowImages.cover(whole, with: base, in: [bounds], bounds: bounds) == nil)
    }

    /// The app that sent a notification is found by its record in the system's stream of
    /// notifications, including a record written after the stream was first read.
    @Test func aNotificationsSenderIsFoundByItsRecord() throws {
        let fixture = BiomeFixture(directory: TemporaryFolder.current.appending(path: "Biome"))
        let first = UUID(), second = UUID()
        var records = [BiomeFixture.notification(from: "com.example.vault", identifier: first.uuidString, at: Date())]
        try fixture.write(records, to: .notificationUsage)
        let senders = NotificationSenders(store: fixture.store)
        #expect(senders.apps(of: first) == ["com.example.vault"])
        #expect(senders.apps(of: second).isEmpty)
        records.append(BiomeFixture.notification(from: "com.example.editor", identifier: second.uuidString, at: Date()))
        try fixture.write(records, to: .notificationUsage)
        #expect(senders.apps(of: second) == ["com.example.editor"])
        // Another device's notifications are not on this Mac's screen.
        let third = UUID()
        try fixture.write([BiomeFixture.notification(from: "com.example.phone", identifier: third.uuidString, at: Date())], to: .notificationUsage, device: "PHONE")
        #expect(senders.apps(of: third).isEmpty)
        // An identifier that records give to two apps names both, in the spelling exclusions compare.
        let fourth = UUID()
        records += [
            BiomeFixture.notification(from: " com.example.Vault", identifier: fourth.uuidString, at: Date()),
            BiomeFixture.notification(from: "com.example.editor", identifier: fourth.uuidString, at: Date()),
        ]
        try fixture.write(records, to: .notificationUsage)
        #expect(senders.apps(of: fourth) == ["com.example.vault", "com.example.editor"])
        let banner = banner(fourth, y: 40)
        #expect(WindowImages.plan(before: [banner], after: [banner], excluded: excluded, sender: senders.apps(of:)) == .covered(hidden: [banner.area]))
    }
}
