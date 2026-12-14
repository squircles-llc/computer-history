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

    private func banner(_ identifier: UUID?, y: CGFloat) -> NotificationBanners.Banner {
        let frame = CGRect(x: 1100, y: y, width: 340, height: 70)
        return NotificationBanners.Banner(identifier: identifier, frame: frame, area: frame)
    }

    /// Only the notifications of apps not excluded are drawn; an excluded app's are named
    /// so that nothing is drawn there.
    @Test func onlyNotificationsOfAppsNotExcludedAreDrawn() {
        let banners = [banner(editor, y: 40), banner(vault, y: 120)]
        #expect(WindowImages.plan(for: banners, excluded: excluded, sender: sender) == .shown(areas: [banners[0].frame], hidden: [banners[1].area]))
        #expect(WindowImages.plan(for: [banners[0]], excluded: excluded, sender: sender) == .shown(areas: [banners[0].frame], hidden: []))
    }

    /// Only a notification known to be of an excluded app is left out. One without a record,
    /// or whose record names no app, is drawn, and so is the whole window when its tree
    /// cannot be read. A window that shows no notification to draw has nothing to draw.
    @Test func aNotificationWhoseAppCannotBeToldIsDrawn() {
        #expect(WindowImages.plan(for: nil, excluded: excluded, sender: sender) == .whole)
        #expect(WindowImages.plan(for: [], excluded: excluded, sender: sender) == .leftOut)
        #expect(WindowImages.plan(for: [banner(vault, y: 40)], excluded: excluded, sender: sender) == .leftOut)
        let banners = [banner(vault, y: 40), banner(nil, y: 120), banner(unknown, y: 200)]
        #expect(WindowImages.plan(for: banners, excluded: excluded, sender: sender) == .shown(areas: [banners[1].frame, banners[2].frame], hidden: [banners[0].area]))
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

    /// Notification Center's window, composed alone, is drawn over the image only around
    /// the notification of an app not excluded, at the display's scale with the origin at the
    /// top left, and never from an excluded app's notification's edge to the side of the
    /// screen it slides from, even where the margins meet.
    @Test(arguments: [false, true]) func theWindowIsDrawnOnlyAroundAllowedNotifications(onTheLeft: Bool) throws {
        // A display of 400 × 200 points at 2 pixels a point, placed right of another.
        let bounds = CGRect(x: 1000, y: 0, width: 400, height: 200)
        let layer = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let base = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let x: CGFloat = onTheLeft ? 1040 : 1260
        let allowed = CGRect(x: x, y: 20, width: 100, height: 40), hidden = CGRect(x: x, y: 70, width: 100, height: 40)
        let image = try ScreenImage(try #require(WindowImages.paste(layer, over: base, in: [allowed], except: [hidden], bounds: bounds)))
        func isLayer(x: CGFloat, y: CGFloat) -> Bool {
            image.withPixels { pixels in
                let offset = Int(y * 2) * image.bytesPerRow + Int((x - bounds.minX) * 2) * 4
                return pixels[offset + 2] > 200 && pixels[offset] < 50
            }
        }
        #expect(isLayer(x: allowed.midX, y: allowed.midY))
        #expect(isLayer(x: allowed.minX + 0.5, y: allowed.minY + 0.5))
        #expect(!isLayer(x: allowed.minX - 1, y: allowed.midY))
        #expect(!isLayer(x: allowed.maxX + 1, y: allowed.midY))
        #expect(!isLayer(x: allowed.midX, y: allowed.minY - 1))
        // The excluded notification's margin wins over the other's frame.
        #expect(!isLayer(x: allowed.midX, y: hidden.minY - WindowImages.margin + 1))
        #expect(isLayer(x: allowed.midX, y: hidden.minY - WindowImages.margin - 1))
        #expect(!isLayer(x: hidden.midX, y: hidden.midY))
        let side = onTheLeft ? bounds.minX + 0.5 : bounds.maxX - 0.5
        #expect(!isLayer(x: side, y: hidden.midY))
    }

    /// Where frames overlap, a translucent part of the window is drawn once, as anywhere else.
    @Test func overlappingFramesDrawTheWindowOnce() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let layer = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
        let base = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let frames = [CGRect(x: 100, y: 20, width: 100, height: 40), CGRect(x: 150, y: 20, width: 100, height: 40)]
        let image = try ScreenImage(try #require(WindowImages.paste(layer, over: base, in: frames, except: [], bounds: bounds)))
        func red(x: Int) -> UInt8 { image.withPixels { $0[80 * image.bytesPerRow + x * 2 * 4 + 2] } }
        #expect(red(x: 120) > 100)
        #expect(red(x: 175) == red(x: 120))
    }

    /// Where the window composed alone holds nothing, the image is unchanged.
    @Test func anEmptyPartOfTheWindowLeavesTheImage() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let layer = try Self.image(width: 800, height: 400, color: nil)
        let base = try Self.image(width: 800, height: 400, color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let image = try ScreenImage(try #require(WindowImages.paste(layer, over: base, in: [CGRect(x: 250, y: 20, width: 100, height: 40)], except: [], bounds: bounds)))
        let isBase = image.withPixels { pixels in
            let offset = 80 * image.bytesPerRow + 600 * 4
            return pixels[offset] > 200 && pixels[offset + 2] < 50
        }
        #expect(isBase)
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
        #expect(WindowImages.plan(for: [banner], excluded: excluded, sender: senders.apps(of:)) == .leftOut)
    }
}
