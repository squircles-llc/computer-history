import AppKit
import OSLog
import Synchronization

/// Images of the screen that the window server composes from a list of windows: every
/// window on screen but this app's own, those of excluded apps, and the pointer's layer.
///
/// Notification Center shows every app's notifications in its own window, several at once,
/// and the window server composes that window with the others, so a notification has the
/// shadow and the glass it has on the screen. While any app is excluded, the notifications
/// the window shows are read from its accessibility tree (`NotificationBanners`), and each
/// is matched to the app that sent it by its record (`NotificationSenders`). Only a
/// notification known to be of an excluded app is left out: an image composed without
/// Notification Center is put over it, from its edge to the side of the screen it slides
/// in and out from. The tree is read apart from the image, so it is read before and after
/// it, and when a reading shows an excluded app's notification and the two differ, or the
/// readings have changed within the last second, the window is left out. A notification whose app cannot be told is in the image, and so is
/// a window whose owner cannot be identified. The system menu bar has no app identifier.
/// Its layer and the executable of its process identify it.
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
    /// The live picture's images are composed on one queue and their pixels made readable
    /// on another, so that the next is composed while the last is prepared.
    private static let liveQueue = DispatchQueue(label: "Capture.WindowImages.live", qos: .userInteractive)
    private static let livePreparation = DispatchQueue(label: "Capture.WindowImages.livePreparation", qos: .userInteractive)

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
    private let shown = Mutex(Shown())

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

    /// An image for the live picture at "Now": the screen as it is, with every app's windows
    /// and notifications, and only this app's own windows and the pointer's layer left out.
    /// It is shown and never recorded, so nothing is identified, read or left out for it.
    /// It waits for no recording image, and its pixels are readable when it returns, so that
    /// showing it does not hold the main thread.
    func liveImage(of bounds: CGRect, while isCurrent: @escaping @Sendable () -> Bool) async throws -> ScreenImage {
        let ownProcessID = ownProcessID
        return try await withCheckedThrowingContinuation { continuation in
            Self.liveQueue.async {
                let composed = Result { () throws -> CGImage in
                    guard isCurrent() else { throw CancellationError() }
                    guard let createImage = Self.createImage,
                          let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]]
                    else { throw ScreenContent.NoImage() }
                    let pointerLayer = Int(CGWindowLevelForKey(.cursorWindow))
                    let numbers = windows.compactMap { info -> CGWindowID? in
                        guard let processID = info[kCGWindowOwnerPID] as? pid_t, let number = info[kCGWindowNumber] as? CGWindowID,
                              processID != ownProcessID, (info[kCGWindowLayer] as? Int ?? 0) < pointerLayer
                        else { return nil }
                        return number
                    }
                    var list = numbers.map { UnsafeRawPointer(bitPattern: UInt($0)) }
                    let array = list.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
                    guard let array, let image = createImage(bounds, array, CGWindowImageOption.bestResolution.rawValue)?.takeRetainedValue() else {
                        throw ScreenContent.NoImage()
                    }
                    return image
                }
                Self.livePreparation.async {
                    continuation.resume(with: composed.flatMap { image in Result { try ScreenImage(image) } })
                }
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
        let centers = Set(centerWindows.map(\.processID))
        let others = included.filter { $0.source != .app(Self.notificationCenter) }
        let before = shownNotifications(of: centers)
        let hiddenBefore = Self.hidden(before, excluded: excludedApps, sender: senders.apps(of:))
        let isSettled = shown.withLock { $0.isSettled(before, at: .now) }
        // Nothing of the window is wanted while every notification in it is of an excluded app, and
        // while they move, where an excluded app's notification is drawn is not known.
        if Self.showsOnlyHidden(before, hidden: hiddenBefore) || !hiddenBefore.isEmpty && !isSettled {
            return try ScreenImage(baseImage(others))
        }
        let image = try baseImage(included)
        // What goes over an excluded app's notification is taken next to the image, so that the two show one moment.
        let base = hiddenBefore.isEmpty ? nil : try baseImage(others)
        // A tree that cannot be read names no excluded app's notification, and a second reading waits as long as the first.
        let after = before == nil ? nil : shownNotifications(of: centers)
        switch Self.plan(before: before, after: after, excluded: excludedApps, sender: senders.apps(of:)) {
        case .whole:
            return try ScreenImage(image)
        case .leftOut:
            return try ScreenImage(base ?? baseImage(others))
        case .covered(let hidden):
            let bands = hidden.compactMap { Self.band(around: $0, in: bounds) }
            guard !bands.isEmpty else { return try ScreenImage(image) }
            let under = try base ?? baseImage(others)
            guard let covered = Self.cover(image, with: under, in: bands, bounds: bounds), let screenImage = try? ScreenImage(covered) else {
                return try ScreenImage(under)
            }
            return screenImage
        }
    }

    /// The notifications that the processes show; `nil` when one cannot be read.
    private func shownNotifications(of processIDs: Set<pid_t>) -> [NotificationBanner]? {
        var banners: [NotificationBanner] = []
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
        /// All of it, as the window server composed it with the other windows.
        case whole
        /// All of it but the excluded apps' notifications, which are at `hidden`, with the
        /// stacks they are in.
        case covered(hidden: [CGRect])
        /// Nothing.
        case leftOut
    }

    /// Where the notifications among `banners` that are known to be of an excluded app can be seen.
    static func hidden(_ banners: [NotificationBanner]?, excluded: ExcludedApps, sender: (UUID) -> Set<String>) -> [CGRect] {
        (banners ?? []).filter { ($0.identifier.map(sender) ?? []).contains(where: excluded.isExcluded) }.map(\.area)
    }

    /// The notifications last read, and since when every reading has shown the same ones.
    /// Notification Center moves a notification to its place over some tenths of a second
    /// (one slides in from the side in about 0.45 s), and the tree does not say whether
    /// one is still moving.
    struct Shown {
        /// How long the readings must have been the same before a notification is taken to be where its frame says.
        static let settlingTime = Duration.seconds(1)

        private var banners: [NotificationBanner]?
        private var since: ContinuousClock.Instant?

        /// Notes the reading `banners` made at `now`; whether the readings have been the same for the settling time.
        mutating func isSettled(_ banners: [NotificationBanner]?, at now: ContinuousClock.Instant) -> Bool {
            guard let banners, banners == self.banners, let since else {
                self.banners = banners
                since = banners == nil ? nil : now
                return false
            }
            return now - since >= Self.settlingTime
        }
    }

    /// Whether every one of the notifications `banners` is among the `hidden` ones of them:
    /// nothing of the window is wanted then, and the image needs no second reading.
    static func showsOnlyHidden(_ banners: [NotificationBanner]?, hidden: [CGRect]) -> Bool {
        guard let banners, !banners.isEmpty else { return false }
        return hidden.count == banners.count
    }

    /// What an image holds of Notification Center's window, which showed `before` when the
    /// image was asked for and `after` once it was taken (`nil` when the notifications could
    /// not be read), while the apps `excluded` are excluded. `sender` gives the apps that records
    /// name as the sender of a notification, and can learn them between the readings. Only a notification known
    /// to be of an excluded app is left out; when one is shown and the readings differ, where
    /// it was in the image is not known.
    static func plan(
        before: [NotificationBanner]?, after: [NotificationBanner]?, excluded: ExcludedApps, sender: (UUID) -> Set<String>
    ) -> NotificationPlan {
        var areas = hidden(before, excluded: excluded, sender: sender)
        for area in hidden(after, excluded: excluded, sender: sender) where !areas.contains(area) { areas.append(area) }
        if areas.isEmpty { return .whole }
        return before == after ? .covered(hidden: areas) : .leftOut
    }

    /// How far around an excluded app's notification nothing of Notification Center is
    /// drawn: its shadow and the glass's edge are outside its frame.
    static let margin: CGFloat = 20

    /// The part of `bounds` where nothing of Notification Center is drawn on account of an
    /// excluded app's notification at `area`: from its edge, with the margin, to the side of
    /// `bounds` that it slides in and out from. `nil` when the notification is not in `bounds`.
    static func band(around area: CGRect, in bounds: CGRect) -> CGRect? {
        // The margin of a notification on the next display is not a part of this one.
        guard area.intersects(bounds) else { return nil }
        var band = area.insetBy(dx: -margin, dy: -margin)
        if band.midX >= bounds.midX {
            band.size.width = bounds.maxX - band.minX
        } else {
            band.size.width = band.maxX - bounds.minX
            band.origin.x = bounds.minX
        }
        band = band.intersection(bounds)
        return band.isNull || band.isEmpty ? nil : band
    }

    /// `image` with `base` in its place inside `bands`, at every pixel a band touches.
    /// `bounds` is what the images are of, in global display coordinates with the origin at
    /// the top left, and the bands are parts of it. `nil` when the images differ in size or
    /// cannot be drawn.
    static func cover(_ image: CGImage, with base: CGImage, in bands: [CGRect], bounds: CGRect) -> CGImage? {
        guard image.width == base.width, image.height == base.height, !bounds.isEmpty, let space = image.colorSpace,
              let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent, bytesPerRow: 0,
                space: space, bitmapInfo: image.bitmapInfo.rawValue
              )
        else { return nil }
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let scaleX = CGFloat(image.width) / bounds.width, scaleY = CGFloat(image.height) / bounds.height
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: whole)
        // The context's origin is at the bottom left.
        let places = bands.map { band in
            let minX = ((band.minX - bounds.minX) * scaleX).rounded(.down), maxX = ((band.maxX - bounds.minX) * scaleX).rounded(.up)
            let minY = ((bounds.maxY - band.maxY) * scaleY).rounded(.down), maxY = ((bounds.maxY - band.minY) * scaleY).rounded(.up)
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        context.clip(to: places)
        context.draw(base, in: whole)
        return context.makeImage()
    }
}
