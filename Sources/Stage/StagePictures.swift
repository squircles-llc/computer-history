#if DEBUG
import AVFoundation
import CoreGraphics
import ImageIO
import OSLog
import UniformTypeIdentifiers

/// Pictures and movies of the stage's display, taken by the app itself.
///
/// The window server composes the windows on the display into one image, as it does for the
/// recorder (`WindowImages`), so the glass has what lies behind it. The app takes them, not
/// a tool run beside it: what `screencapture` gets depends on the program that runs it,
/// while an app's own windows are always in the images it composes.
nonisolated final class StagePictures: Sendable {
    private typealias CreateImage = @convention(c) (CGRect, CFArray, CGWindowImageOption.RawValue) -> Unmanaged<CGImage>?

    private static let createImage: CreateImage? = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImageFromArray").map {
        unsafeBitCast($0, to: CreateImage.self)
    }

    /// The frames a movie is made at, at most: as many as the window server composes in time.
    private static let framesPerSecond = 30.0

    private let displayID: CGDirectDisplayID
    /// The movies being made: the app quits only once they are written.
    private let films = DispatchGroup()
    private let logger = Logger(subsystem: "Stage", category: "StagePictures")

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    /// An image of the display, at its pixels: the app's windows, the menu bar and the desktop.
    func image() -> CGImage? {
        guard let createImage = Self.createImage else {
            logger.fault("CGWindowListCreateImageFromArray is missing: the stage takes no pictures")
            return nil
        }
        let bounds = CGDisplayBounds(displayID)
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let menuBarLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        var included: [UnsafeRawPointer?] = windows.compactMap { window in
            guard let number = window[kCGWindowNumber] as? CGWindowID,
                  let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  frame.intersects(bounds)
            else { return nil }
            // The app's windows over the desktop and the menu bar, as the display shows them to
            // someone who uses the Mac. The window that covers every display while the Mac is
            // locked, and the system's other windows above the app's, are left out.
            let level = window[kCGWindowLayer] as? Int ?? 0
            guard window[kCGWindowOwnerPID] as? pid_t == ownProcessID || level < 0 || level == menuBarLevel else { return nil }
            return UnsafeRawPointer(bitPattern: UInt(number))
        }
        let list = included.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
        guard let list else { return nil }
        return createImage(bounds, list, CGWindowImageOption.bestResolution.rawValue)?.takeRetainedValue()
    }

    /// Writes a picture of the display as PNG.
    func shoot(to url: URL) -> Bool {
        guard let image = image(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    /// Makes a movie of the display for `seconds`, in a task of its own, and returns at once.
    func film(to url: URL, seconds: TimeInterval) {
        films.enter()
        Task.detached(priority: .userInitiated) { [self] in
            defer { films.leave() }
            do {
                try await record(to: url, seconds: seconds)
            } catch {
                logger.error("The stage could not make the movie \(url.path, privacy: .public): \(error)")
            }
        }
    }

    /// Calls `body` on a queue of its own once every movie begun is written.
    func whenFilmsEnd(_ body: @escaping @Sendable () -> Void) {
        films.notify(queue: .global(qos: .userInitiated), execute: body)
    }

    private struct NoImage: Error {}

    private func record(to url: URL, seconds: TimeInterval) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let first = image() else { throw NoImage() }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: first.width, AVVideoHeightKey: first.height,
        ])
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: first.width, kCVPixelBufferHeightKey: first.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ] as CFDictionary, &pool)
        guard let pool else { throw NoImage() }
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        // Each frame is placed at the time it was taken, however long composing it took; a
        // frame the encoder has no room for is left out.
        let start = CACurrentMediaTime()
        var image: CGImage? = first
        var last = CMTime.zero
        while true {
            let taken = CMTime(seconds: CACurrentMediaTime() - start, preferredTimescale: 600)
            if let image, let buffer = Self.pixelBuffer(of: image, from: pool), (try? receiver.appendImmediately(buffer, with: taken)) == true {
                last = taken
            }
            let wait = 1 / Self.framesPerSecond - (CACurrentMediaTime() - start - taken.seconds)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard CACurrentMediaTime() - start < seconds else { break }
            image = self.image()
        }
        receiver.finish()
        writer.endSession(atSourceTime: last + CMTime(seconds: 1 / Self.framesPerSecond, preferredTimescale: 600))
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    /// The image drawn into a buffer of the pool, which nothing writes to after.
    private static func pixelBuffer(of image: CGImage, from pool: CVPixelBufferPool) -> CVReadOnlyPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let made else { return nil }
        CVPixelBufferLockBaseAddress(made, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(made), width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(made), space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        CVPixelBufferUnlockBaseAddress(made, [])
        guard context != nil else { return nil }
        if let colorSpace = image.colorSpace {
            CVBufferSetAttachment(made, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        }
        nonisolated(unsafe) let finished = made
        return CVReadOnlyPixelBuffer(unsafeBuffer: finished)
    }
}
#endif
