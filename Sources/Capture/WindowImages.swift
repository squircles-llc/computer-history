import AppKit
import OSLog
import Synchronization

/// Images of the screen that the window server composes from a list of windows: every
/// window on screen but this app's own, those of excluded apps, private browser windows
/// (`PrivateWindows`), and the pointer's layer.
///
/// While any app is excluded, Notification Center's window is left out too. It shows every
/// app's notifications, several at once in the one window, and nothing ties a part of its
/// pixels to the app that sent it at the moment the image is composed: its accessibility
/// tree is read apart from the image, and can show one notification while the image holds
/// the next. So a notification of an excluded app is in no frame, nor are the others while
/// an app is excluded.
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

    private let excludedBundleIDs: Set<String>
    private let privateWindows: PrivateWindows
    private let ownProcessID = ProcessInfo.processInfo.processIdentifier
    /// The bundle identifier of each process with a window on screen at the last image.
    private let bundleIDs = Mutex<[pid_t: String]>([:])

    init(excludedBundleIDs: Set<String>, privateWindows: PrivateWindows) throws {
        guard Self.createImage != nil else {
            Logger(subsystem: "Capture", category: "WindowImages").fault("\(Unavailable().localizedDescription, privacy: .public)")
            throw Unavailable()
        }
        self.excludedBundleIDs = excludedBundleIDs
        self.privateWindows = privateWindows
    }

    /// An image of `bounds`, in global display coordinates, at the pixels of the display.
    func image(of bounds: CGRect) async throws -> ScreenImage {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(with: Result { try self.composedImage(of: bounds) })
            }
        }
    }

    private func composedImage(of bounds: CGRect) throws -> ScreenImage {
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
        var included: [UnsafeRawPointer?] = []
        for window in shown where !Self.isLeftOut(window.bundleID, excluded: excludedBundleIDs) && !leftOut.contains(window.id) {
            included.append(UnsafeRawPointer(bitPattern: UInt(window.id)))
        }
        let list = included.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
        guard let list, let image = createImage(bounds, list, CGWindowImageOption.bestResolution.rawValue)?.takeRetainedValue() else {
            throw ScreenContent.NoImage()
        }
        return try ScreenImage(image)
    }

    /// The process that shows notifications on the screen.
    static let notificationCenter = "com.apple.notificationcenterui"

    /// Whether the windows of the app `bundleID` are left out of the images while the apps
    /// `excluded` are excluded.
    static func isLeftOut(_ bundleID: String, excluded: Set<String>) -> Bool {
        guard !excluded.isEmpty else { return false }
        return excluded.contains(bundleID) || bundleID == notificationCenter
    }
}
