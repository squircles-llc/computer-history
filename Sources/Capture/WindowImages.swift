import AppKit
import OSLog

/// Images of the screen that the window server composes from a list of windows: every
/// window on screen but this app's own, those of excluded apps, and the pointer's layer.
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
nonisolated struct WindowImages: Sendable {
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
    private let ownProcessID = ProcessInfo.processInfo.processIdentifier

    init(excludedBundleIDs: Set<String>) throws {
        guard Self.createImage != nil else {
            Logger(subsystem: "Capture", category: "WindowImages").fault("\(Unavailable().localizedDescription, privacy: .public)")
            throw Unavailable()
        }
        self.excludedBundleIDs = excludedBundleIDs
    }

    /// An image of `bounds`, in global display coordinates, at the pixels of the display.
    func image(of bounds: CGRect) async throws -> ScreenImage {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(with: Result { try composedImage(of: bounds) })
            }
        }
    }

    private func composedImage(of bounds: CGRect) throws -> ScreenImage {
        guard let createImage = Self.createImage,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]]
        else { throw ScreenContent.NoImage() }
        // The pointer's layer holds the window server's own indicators; a screen image has no pointer.
        let pointerLayer = Int(CGWindowLevelForKey(.cursorWindow))
        var bundleIDs: [pid_t: String] = [:]
        var included: [UnsafeRawPointer?] = []
        for window in windows {
            guard let processID = window[kCGWindowOwnerPID] as? pid_t, let number = window[kCGWindowNumber] as? CGWindowID,
                  processID != ownProcessID, (window[kCGWindowLayer] as? Int ?? 0) < pointerLayer
            else { continue }
            if !excludedBundleIDs.isEmpty {
                if bundleIDs[processID] == nil { bundleIDs[processID] = NSRunningApplication(processIdentifier: processID)?.bundleIdentifier ?? "" }
                if let bundleID = bundleIDs[processID], excludedBundleIDs.contains(bundleID) { continue }
            }
            included.append(UnsafeRawPointer(bitPattern: UInt(number)))
        }
        let list = included.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
        guard let list, let image = createImage(bounds, list, CGWindowImageOption.bestResolution.rawValue)?.takeRetainedValue() else {
            throw ScreenContent.NoImage()
        }
        return try ScreenImage(image)
    }
}
