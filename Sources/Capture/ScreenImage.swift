import CoreGraphics
import Foundation

/// An image of a display, with its pixels read where the system put them.
///
/// The change filter reads every pixel of every image, and copying them out first cost
/// more than the comparison itself (a 5K image is 59 MB, and each copy faults in as much
/// new memory), so the bytes are read in place: Core Graphics lends the image's own memory
/// for as long as it is asked to. The functions that do so are not declared by the SDK, so
/// they are looked up by name; without them no image is made (`Failure.bytesNotLent`), and
/// no copy stands in. Holding a `ScreenImage` holds the system's image.
nonisolated final class ScreenImage: ScreenPixels, Sendable {
    enum Failure: LocalizedError {
        /// The image is not 8 bits a component in 32 bits a pixel, blue first, the only layout a screen image comes in.
        case unexpectedImageLayout
        case noPixels
        case bytesNotLent

        var errorDescription: String? {
            switch self {
            case .unexpectedImageLayout: "The screen image is not in 32-bit BGRA"
            case .noPixels: "The screen image has no pixels"
            case .bytesNotLent: "Core Graphics does not lend a screen image's bytes (CGDataProviderRetainBytePtr is missing or refused)"
            }
        }
    }

    let hasAlpha: Bool
    let width: Int
    let height: Int
    let bytesPerRow: Int
    /// The colors the pixel values are in: those of the display.
    var colorSpace: CGColorSpace? { image.colorSpace }
    /// The system's image. Its pixels are readable for as long as this object lives.
    let image: CGImage
    /// Only read, to give the bytes back.
    private nonisolated(unsafe) let provider: CGDataProvider
    private nonisolated(unsafe) let bytes: UnsafeRawPointer

    init(_ image: CGImage) throws {
        let alpha = image.alphaInfo
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8, image.byteOrderInfo == .order32Little,
              alpha == .premultipliedFirst || alpha == .noneSkipFirst
        else { throw Failure.unexpectedImageLayout }
        guard let provider = image.dataProvider else { throw Failure.noPixels }
        guard let lending = Self.lending, let bytes = lending.lend(provider) else { throw Failure.bytesNotLent }
        hasAlpha = alpha == .premultipliedFirst
        width = image.width
        height = image.height
        bytesPerRow = image.bytesPerRow
        self.image = image
        self.provider = provider
        self.bytes = bytes
    }

    deinit {
        Self.lending?.giveBack(provider)
    }

    func withPixels<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try body(UnsafeRawBufferPointer(start: bytes, count: bytesPerRow * (height - 1) + width * 4))
    }

    private typealias Lend = @convention(c) (CGDataProvider) -> UnsafeRawPointer?
    private typealias GiveBack = @convention(c) (CGDataProvider) -> Void

    private static let lending: (lend: Lend, giveBack: GiveBack)? = {
        let handle = dlopen(nil, RTLD_NOW)
        guard let lend = dlsym(handle, "CGDataProviderRetainBytePtr"), let giveBack = dlsym(handle, "CGDataProviderReleaseBytePtr") else { return nil }
        return (unsafeBitCast(lend, to: Lend.self), unsafeBitCast(giveBack, to: GiveBack.self))
    }()
}
