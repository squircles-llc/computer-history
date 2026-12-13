import CoreGraphics
import CoreVideo

/// The last image of a display that the change filter kept, in memory of the app's own: what
/// each new image is compared with, and what the kept frame is converted from.
///
/// It is one surface for the life of the filter. Keeping an image copies into it only the rows
/// that differ, and the surface stays mapped, so neither the comparison nor the conversion
/// faults in new memory for it; Core Image reads the surface where it is.
nonisolated final class KeptImage: ScreenPixels {
    enum Failure: Error {
        case noPixelBuffer(CVReturn)
    }

    /// The source layout. Skipped bytes are always stored as opaque.
    private(set) var hasAlpha = false
    let width: Int
    let height: Int
    let bytesPerRow: Int
    /// The colors the pixel values are in: those of the display.
    private(set) var colorSpace: CGColorSpace?
    /// 32-bit BGRA, backed by a surface. Written only by `replaceRows(with:)`.
    let pixelBuffer: CVPixelBuffer

    /// A copy of `image`.
    init(_ image: ScreenImage) throws {
        var made: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let status = CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
        guard status == kCVReturnSuccess, let made else { throw Failure.noPixelBuffer(status) }
        pixelBuffer = made
        width = image.width
        height = image.height
        bytesPerRow = CVPixelBufferGetBytesPerRow(made)
        replaceRows(with: image, among: 0..<image.height)
    }

    func withPixels<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        return try body(UnsafeRawBufferPointer(start: CVPixelBufferGetBaseAddress(pixelBuffer), count: bytesPerRow * height))
    }

    /// Lends the pixels to `body` as an image. The image is this memory, not a copy: it is
    /// valid only inside `body`, and only while nothing keeps a new image.
    func withImage<Result>(_ body: (CGImage) throws -> Result) rethrows -> Result? {
        try withPixels { bytes in
            guard let base = bytes.baseAddress,
                  let provider = CGDataProvider(dataInfo: nil, data: base, size: bytes.count, releaseData: { _, _, _ in }),
                  let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(
                      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: space,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
                  )
            else { return nil }
            return try body(image)
        }
    }

    /// Makes this the same as `image`, which has its shape and differs from it only in `rows`,
    /// by copying those of them that differ.
    func replaceRows(with image: ScreenImage, among rows: some Sequence<Int>) {
        precondition(image.width == width && image.height == height)
        hasAlpha = image.hasAlpha
        colorSpace = image.colorSpace
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let rowLength = width * 4
        image.withPixels { source in
            guard let sourceBase = source.baseAddress else { return }
            for row in rows {
                let from = sourceBase + row * image.bytesPerRow, to = base + row * bytesPerRow
                // Check actual destination alpha even if the input skips it.
                // A previous image could have left translucent pixels here.
                if Self.samePixels(to, from, width: width, oldMask: 0, newMask: image.opaqueMask) { continue }
                if image.hasAlpha {
                    memcpy(to, from, rowLength)
                } else {
                    Self.copyOpaqueRow(from: from, to: to, width: width)
                }
            }
        }
    }

    /// The destination is BGRA. In a color conversion an unused byte left here
    /// would be treated as premultiplied alpha before the frame is made opaque.
    private static func copyOpaqueRow(from: UnsafeRawPointer, to: UnsafeMutableRawPointer, width: Int) {
        var x = 0
        while x + 16 <= width {
            let pixels = from.loadUnaligned(fromByteOffset: x * 4, as: SIMD16<UInt32>.self)
            to.storeBytes(of: pixels | 0xff00_0000, toByteOffset: x * 4, as: SIMD16<UInt32>.self)
            x += 16
        }
        while x < width {
            let pixel = from.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self)
            to.storeBytes(of: pixel | 0xff00_0000, toByteOffset: x * 4, as: UInt32.self)
            x += 1
        }
    }
}
