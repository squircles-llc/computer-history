import AppKit
import OSLog
import Synchronization

/// Images of the screen that the window server composes from a list of windows: every
/// window on screen but this app's own, those of excluded apps, and the pointer's layer.
///
/// Notification Center shows every app's notifications in its own window, several at once,
/// so while any app is excluded its window is not composed with the others. The
/// notifications it shows are read from its accessibility tree (`NotificationBanners`), and
/// each is matched to the app that sent it by its record (`NotificationSenders`). The image
/// is composed without Notification Center, and the window, composed alone, is drawn over it
/// only inside the frame of a notification of an app not excluded, never where an excluded
/// app's is, from its edge to the side of the screen it slides in and out from. So a notification the
/// tree does not show yet, or no longer shows, is in no image. The tree is read apart from
/// the images, so it is read again after them, and when the notifications changed in
/// between, the window is left out. Only what is known to be of an excluded app is left out: a
/// notification that names no record, or whose record names no app, is drawn; when the tree
/// cannot be read the whole window is in the image; and a window whose owner cannot be
/// identified is in it too. The system menu bar has no app identifier. Its layer and the
/// executable of its process identify it.
///
/// An image is taken with one call each time. A stream that stays open makes the system
/// treat the display as shared, and the system silences every notification while a display
/// is shared, and so does a single ScreenCaptureKit image taken as a sample buffer, for a
/// few milliseconds. A single image taken as a `CGImage` does not, but each shows the
/// screen-capture indicator in the menu bar for a moment, so at one image every capture
/// interval the indicator blinks and moves the menu bar. The window server shows the indicator for an
/// image it composes too, and keeps it for some seconds after, so it stays on steadily while
/// capture runs, without the display being treated as shared.
///
/// The function that composes the image is no longer declared by the SDK, so it is looked
/// up by name. Without it nothing is recorded, and starting capture fails with
/// `Unavailable`; no other way of taking images stands in for it.
nonisolated final class WindowImages: Sendable {
    struct Unavailable: LocalizedError {
        var errorDescription: String? { "The window server does not compose images of windows (CGWindowListCreateImageFromArray is missing)" }
    }

    private typealias CreateImage = @convention(c) (CGRect, CFArray, CGWindowImageOption.RawValue) -> Unmanaged<CGImage>?

    private static let createImage: CreateImage? = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImageFromArray").map {
        unsafeBitCast($0, to: CreateImage.self)
    }

    /// One queue for the calls, which wait for the window server.
    private static let queue = DispatchQueue(label: "Capture.WindowImages", qos: .utility)

    /// The window server has no app identifier, and any app can choose the menu level or
    /// the same title, so the executable of the process tells which window is the system's
    /// menu bar. A window whose owner cannot be identified is no excluded app's: the user
    /// names the apps to leave out, and only a window known to be of one of them is left out.
    enum Source: Equatable {
        case app(String)
        case windowServer

        static func identify(bundleID: String?, executable: () -> String?, serverPath: String) -> Source? {
            if let bundleID, ExcludedApps.reportedIdentifier(bundleID) != nil { return .app(bundleID) }
            return executable() == serverPath ? .windowServer : nil
        }
    }

    struct Window {
        var id: CGWindowID
        var processID: pid_t
        /// `nil` if its app cannot be identified, or if no exclusion or menu check needs it.
        var source: Source?
        var layer: Int

        var isMenuBar: Bool { source == .windowServer && layer == CGWindowLevelForKey(.mainMenuWindow) }

        func isIncluded(excluding apps: ExcludedApps) -> Bool {
            if case .app(let bundleID) = source { return !apps.isExcluded(bundleID) }
            return true
        }
    }

    /// The app whose menus appear in the bar can differ from the app receiving keys.
    struct MenuApp: Equatable {
        let processID: pid_t
        let bundleID: String?
    }

    /// The menu bar shows the menus of one app, so it is left out with that app, and with
    /// this app's own windows. A switch to another app while the image is being taken can
    /// change which menus it shows. In that case compose the image again without the bar.
    static func withMenuBar<Image>(
        _ windows: [Window], excluding apps: ExcludedApps, ownProcessID: pid_t,
        menuApp: () -> MenuApp?, compose: ([Window]) throws -> Image
    ) rethrows -> Image {
        guard windows.contains(where: \.isMenuBar) else { return try compose(windows) }
        let app = menuApp()
        if app?.processID != ownProcessID, !apps.isExcluded(app?.bundleID) {
            let image = try compose(windows)
            if menuApp() == app { return image }
        }
        return try compose(windows.filter { !$0.isMenuBar })
    }

    private static let serverPath: String = {
        let url = URL(filePath: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer")
        if !FileManager.default.isExecutableFile(atPath: url.path) {
            Logger(subsystem: "Capture", category: "WindowImages").error("Cannot identify the system menu bar at the Window Server path")
        }
        return url.resolvingSymlinksInPath().path
    }()

    private let excludedApps: ExcludedApps
    private let notifications: NotificationBanners
    private let senders: NotificationSenders
    private let ownProcessID = ProcessInfo.processInfo.processIdentifier
    private let sources = Mutex(Sources())

    init(excludedApps: ExcludedApps, notifications: NotificationBanners, senders: NotificationSenders) throws {
        guard Self.createImage != nil else {
            Logger(subsystem: "Capture", category: "WindowImages").fault("\(Unavailable().localizedDescription, privacy: .public)")
            throw Unavailable()
        }
        self.excludedApps = excludedApps
        self.notifications = notifications
        self.senders = senders
    }

    /// An image of `bounds`, in global display coordinates, at the pixels of the display.
    func image(of bounds: CGRect, while isCurrent: @escaping @Sendable () -> Bool) async throws -> ScreenImage {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(with: Result { try self.composedImage(of: bounds, while: isCurrent) })
            }
        }
    }

    /// Each display image has its own window list. Reuse an identified app from the
    /// previous list only when the kernel confirms the same execution of the process.
    struct Sources {
        private struct Process {
            let version: Int32?
            let source: Source?
        }

        private var previous: [pid_t: Process] = [:]

        mutating func includedWindows(
            in windows: [[CFString: Any]], excluding apps: ExcludedApps, ownProcessID: pid_t,
            version: (pid_t) -> Int32?, identify: (pid_t) -> Source?
        ) -> [Window] {
            var current = Dictionary<pid_t, Process>(minimumCapacity: previous.count)
            func source(of pid: pid_t) -> Source? {
                if let known = current[pid] { return known.source }
                let execution = version(pid)
                let source: Source?
                if let execution, let last = previous[pid], last.version == execution, let known = last.source {
                    source = known
                } else {
                    source = identify(pid)
                }
                current[pid] = Process(version: execution, source: source)
                return source
            }

            let pointerLayer = Int(CGWindowLevelForKey(.cursorWindow))
            let menuLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
            let isExcluding = !apps.identifiers.isEmpty
            let included = windows.compactMap { info -> Window? in
                let layer = info[kCGWindowLayer] as? Int ?? 0
                guard let processID = info[kCGWindowOwnerPID] as? pid_t, let number = info[kCGWindowNumber] as? CGWindowID,
                      processID != ownProcessID, layer < pointerLayer
                else { return nil }
                // Without exclusions only the shared menu bar needs to be identified.
                let owner = isExcluding || layer == menuLayer ? source(of: processID) : nil
                let window = Window(id: number, processID: processID, source: owner, layer: layer)
                return window.isIncluded(excluding: apps) ? window : nil
            }
            previous = current
            return included
        }
    }

    /// `isCurrent` tells whether the request is still wanted: one made before the choices
    /// changed composes nothing.
    private func composedImage(of bounds: CGRect, while isCurrent: () -> Bool) throws -> ScreenImage {
        guard isCurrent() else { throw CancellationError() }
        guard let createImage = Self.createImage,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]]
        else { throw ScreenContent.NoImage() }
        let included = sources.withLock { sources in
            sources.includedWindows(
                in: windows, excluding: excludedApps, ownProcessID: ownProcessID, version: ProcessInfo.executionVersion(of:)
            ) { processID in
                Source.identify(
                    bundleID: NSRunningApplication(processIdentifier: processID)?.bundleIdentifier,
                    executable: { ProcessInfo.executablePath(of: processID) }, serverPath: Self.serverPath
                )
            }
        }
        func compose(_ windows: [Window]) throws -> CGImage {
            guard isCurrent() else { throw CancellationError() }
            var list = windows.map { UnsafeRawPointer(bitPattern: UInt($0.id)) }
            let array = list.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
            guard let array, let image = createImage(bounds, array, CGWindowImageOption.bestResolution.rawValue)?.takeRetainedValue() else {
                throw ScreenContent.NoImage()
            }
            return image
        }
        func baseImage(_ windows: [Window]) throws -> CGImage {
            try Self.withMenuBar(windows, excluding: excludedApps, ownProcessID: ownProcessID, menuApp: {
                NSWorkspace.shared.menuBarOwningApplication.map {
                    MenuApp(processID: $0.processIdentifier, bundleID: $0.bundleIdentifier)
                }
            }, compose: compose)
        }
        guard !excludedApps.identifiers.isEmpty else { return try ScreenImage(baseImage(included)) }
        let centerWindows = included.filter { $0.source == .app(Self.notificationCenter) }
        guard !centerWindows.isEmpty else { return try ScreenImage(baseImage(included)) }
        let others = included.filter { $0.source != .app(Self.notificationCenter) }
        let centers = Set(centerWindows.map(\.processID))
        let before = shownNotifications(of: centers)
        let plan = Self.plan(for: before, excluded: excludedApps, sender: senders.apps(of:))
        if plan == .whole { return try ScreenImage(baseImage(included)) }
        guard case .shown(let areas, let hidden) = plan, areas.contains(where: { $0.intersects(bounds) })
        else { return try ScreenImage(baseImage(others)) }
        let base = try baseImage(others)
        guard let layer = try? compose(centerWindows), shownNotifications(of: centers) == before,
              let image = Self.paste(layer, over: base, in: areas, except: hidden, bounds: bounds),
              let screenImage = try? ScreenImage(image)
        else { return try ScreenImage(base) }
        return screenImage
    }

    /// The notifications that the processes show; `nil` when one cannot be read.
    private func shownNotifications(of processIDs: Set<pid_t>) -> [NotificationBanners.Banner]? {
        var banners: [NotificationBanners.Banner] = []
        for processID in processIDs.sorted() {
            guard let shown = notifications.read(processID) else { return nil }
            banners += shown
        }
        return banners
    }

    /// The process that shows notifications on the screen.
    static let notificationCenter = "com.apple.notificationcenterui"

    /// What an image holds of Notification Center's window.
    enum NotificationPlan: Equatable {
        /// Nothing.
        case leftOut
        /// All of it: the notifications cannot be read, so none is known to be of an excluded app.
        case whole
        /// Only the notifications' frames `areas`, of apps not known to be excluded; the
        /// excluded apps' are at `hidden`, with the stacks they are in.
        case shown(areas: [CGRect], hidden: [CGRect])
    }

    /// What an image holds of Notification Center's window while it shows `banners` (`nil`
    /// when they could not be read) and the apps `excluded` are excluded. `sender` gives the
    /// apps that records name as the sender of a notification. A notification whose app cannot
    /// be told is drawn.
    static func plan(for banners: [NotificationBanners.Banner]?, excluded: ExcludedApps, sender: (UUID) -> Set<String>) -> NotificationPlan {
        guard let banners else { return .whole }
        var areas: [CGRect] = [], hidden: [CGRect] = []
        for banner in banners {
            let apps = banner.identifier.map(sender) ?? []
            if apps.contains(where: excluded.isExcluded) { hidden.append(banner.area) } else { areas.append(banner.frame) }
        }
        return areas.isEmpty ? .leftOut : .shown(areas: areas, hidden: hidden)
    }

    /// How far around an excluded app's notification nothing of Notification Center is
    /// drawn: its shadow and the glass's edge are outside its frame.
    static let margin: CGFloat = 20

    /// `base` with what `layer` holds inside the frames `areas`, but not at `hidden`, each
    /// from its edge, with the margin, to the side of `bounds` that it slides in and out
    /// from. Nothing is drawn outside the frames, not even their shadows: a notification that
    /// the tree does not show yet can be drawn right beside one it shows. `bounds` is what
    /// the images are of, in global display coordinates with the origin at the top left.
    /// `nil` when the images differ in size or cannot be drawn.
    static func paste(_ layer: CGImage, over base: CGImage, in areas: [CGRect], except hidden: [CGRect], bounds: CGRect) -> CGImage? {
        guard layer.width == base.width, layer.height == base.height, !bounds.isEmpty, let space = base.colorSpace,
              let context = CGContext(
                data: nil, width: base.width, height: base.height, bitsPerComponent: base.bitsPerComponent, bytesPerRow: 0,
                space: space, bitmapInfo: base.bitmapInfo.rawValue
              )
        else { return nil }
        let whole = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let scaleX = CGFloat(base.width) / bounds.width, scaleY = CGFloat(base.height) / bounds.height
        /// The pixels of a part of `bounds`, whole pixels inside it or, `outward`, every pixel
        /// it touches; the context's origin is at the bottom left.
        func pixels(_ rect: CGRect, outward: Bool) -> CGRect? {
            let rect = rect.intersection(bounds)
            guard !rect.isNull, !rect.isEmpty else { return nil }
            let minX = (rect.minX - bounds.minX) * scaleX, maxX = (rect.maxX - bounds.minX) * scaleX
            let minY = (bounds.maxY - rect.maxY) * scaleY, maxY = (bounds.maxY - rect.minY) * scaleY
            let place = outward
                ? CGRect(x: minX.rounded(.down), y: minY.rounded(.down), width: maxX.rounded(.up) - minX.rounded(.down), height: maxY.rounded(.up) - minY.rounded(.down))
                : CGRect(x: minX.rounded(.up), y: minY.rounded(.up), width: maxX.rounded(.down) - minX.rounded(.up), height: maxY.rounded(.down) - minY.rounded(.up))
            return place.width > 0 && place.height > 0 ? place : nil
        }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(base, in: whole)
        // One drawing clipped to every frame at once, so that where frames overlap the layer is not drawn twice.
        let places = areas.compactMap { pixels($0, outward: false) }
        if !places.isEmpty {
            context.saveGState()
            context.clip(to: places)
            context.setBlendMode(.normal)
            context.draw(layer, in: whole)
            context.restoreGState()
        }
        for area in hidden {
            var band = area.insetBy(dx: -margin, dy: -margin)
            if band.midX >= bounds.midX {
                band.size.width = bounds.maxX - band.minX
            } else {
                band.size.width = band.maxX - bounds.minX
                band.origin.x = bounds.minX
            }
            guard let place = pixels(band, outward: true) else { continue }
            context.saveGState()
            context.clip(to: place)
            context.draw(base, in: whole)
            context.restoreGState()
        }
        return context.makeImage()
    }
}
