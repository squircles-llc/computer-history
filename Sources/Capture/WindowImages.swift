import AppKit
import OSLog
import Synchronization

/// Images of the screen that the window server composes from a list of windows: every
/// window on screen but this app's own, those of excluded apps, private browser windows
/// (`PrivateWindows`), and the pointer's layer.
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
/// between, the window is left out. It is left out too when the tree cannot be read, when a
/// notification names no record, or when no record names its app. While any app is
/// excluded, a window whose app cannot be told is left out as well.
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

    private let excludedApps: ExcludedApps
    private let privateWindows: PrivateWindows
    private let notifications: NotificationBanners
    private let senders: NotificationSenders
    private let ownProcessID = ProcessInfo.processInfo.processIdentifier
    /// The bundle identifier of each process with a window on screen at the last image.
    private let bundleIDs = Mutex<[pid_t: String]>([:])

    init(excludedApps: ExcludedApps, privateWindows: PrivateWindows, notifications: NotificationBanners, senders: NotificationSenders) throws {
        guard Self.createImage != nil else {
            Logger(subsystem: "Capture", category: "WindowImages").fault("\(Unavailable().localizedDescription, privacy: .public)")
            throw Unavailable()
        }
        self.excludedApps = excludedApps
        self.privateWindows = privateWindows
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

    /// `isCurrent` tells whether the request is still wanted: one made before the choices
    /// changed composes nothing.
    private func composedImage(of bounds: CGRect, while isCurrent: () -> Bool) throws -> ScreenImage {
        guard isCurrent() else { throw CancellationError() }
        guard let createImage = Self.createImage,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]]
        else { throw ScreenContent.NoImage() }
        // The pointer's layer holds the window server's own indicators; a screen image has no pointer.
        let pointerLayer = Int(CGWindowLevelForKey(.cursorWindow))
        let shown = bundleIDs.withLock { known in
            // A process that ended may have its number taken by another app's.
            let processes = Set(windows.compactMap { $0[kCGWindowOwnerPID] as? pid_t })
            known = known.filter { processes.contains($0.key) }
            return windows.compactMap { window -> PrivateWindows.Window? in
                guard let processID = window[kCGWindowOwnerPID] as? pid_t, let number = window[kCGWindowNumber] as? CGWindowID,
                      processID != ownProcessID, (window[kCGWindowLayer] as? Int ?? 0) < pointerLayer
                else { return nil }
                // Only a found identifier is kept: one not found yet is looked up again.
                if known[processID] == nil { known[processID] = NSRunningApplication(processIdentifier: processID)?.bundleIdentifier }
                return PrivateWindows.Window(id: number, processID: processID, bundleID: known[processID] ?? "")
            }
        }
        let leftOut = privateWindows.leftOut(of: shown)
        let isExcluding = !excludedApps.identifiers.isEmpty
        // While any app is excluded, a window whose app cannot be told may be an excluded app's.
        let included = shown.filter { !excludedApps.isExcluded($0.bundleID) && !leftOut.contains($0.id) }
        func compose(_ windows: [PrivateWindows.Window]) throws -> CGImage {
            guard isCurrent() else { throw CancellationError() }
            var list = windows.map { UnsafeRawPointer(bitPattern: UInt($0.id)) }
            let array = list.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
            guard let array, let image = createImage(bounds, array, CGWindowImageOption.bestResolution.rawValue)?.takeRetainedValue() else {
                throw ScreenContent.NoImage()
            }
            return image
        }
        let centerWindows = included.filter { $0.bundleID == Self.notificationCenter }
        guard isExcluding, !centerWindows.isEmpty else { return try ScreenImage(compose(included)) }
        let others = included.filter { $0.bundleID != Self.notificationCenter }
        let centers = Set(centerWindows.map(\.processID))
        let before = shownNotifications(of: centers)
        guard case .shown(let areas, let hidden) = Self.plan(for: before, excluded: excludedApps, sender: senders.app(of:)),
              areas.contains(where: { $0.intersects(bounds) })
        else { return try ScreenImage(compose(others)) }
        let base = try compose(others)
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
        /// Only the notifications' frames `areas`, of apps not excluded; the excluded apps' are
        /// at `hidden`, with the stacks they are in.
        case shown(areas: [CGRect], hidden: [CGRect])
    }

    /// What an image holds of Notification Center's window while it shows `banners` (`nil`
    /// when they could not be read) and the apps `excluded` are excluded. `sender` gives the
    /// app that sent a notification.
    static func plan(for banners: [NotificationBanners.Banner]?, excluded: ExcludedApps, sender: (UUID) -> String?) -> NotificationPlan {
        guard let banners else { return .leftOut }
        var areas: [CGRect] = [], hidden: [CGRect] = []
        for banner in banners {
            guard let identifier = banner.identifier, let app = sender(identifier), !app.isEmpty else { return .leftOut }
            if excluded.isExcluded(app) { hidden.append(banner.area) } else { areas.append(banner.frame) }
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
