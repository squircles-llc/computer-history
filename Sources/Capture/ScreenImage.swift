import CoreGraphics
import Foundation

/// The pixels of an image of a display, read out of the image the system gave.
///
/// Whoever looks at a screen image (the change filter, the converter) reads these bytes,
/// not the image: the bytes are read from the system's image once, and what is kept of an
/// image afterwards is ordinary memory that goes when its last user lets go of it.
nonisolated struct ScreenImage: Sendable {
    enum Failure: Error {
        /// The image is not 8 bits a component in 32 bits a pixel, blue first, the only layout a screen image comes in.
        case unexpectedImageLayout
        case noPixels
    }

    let width: Int
    let height: Int
    let bytesPerRow: Int
    /// The colors the pixel values are in: those of the display.
    let colorSpace: CGColorSpace?
    /// Rows of pixels from the top, each pixel blue, green, red and a fourth byte.
    let pixels: Data

    init(_ image: CGImage) throws {
        let alpha = image.alphaInfo
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8, image.bitmapInfo.contains(.byteOrder32Little),
              alpha == .premultipliedFirst || alpha == .noneSkipFirst
        else { throw Failure.unexpectedImageLayout }
        guard let pixels = image.dataProvider?.data, CFDataGetLength(pixels) >= image.bytesPerRow * image.height else { throw Failure.noPixels }
        width = image.width
        height = image.height
        bytesPerRow = image.bytesPerRow
        colorSpace = image.colorSpace
        self.pixels = pixels as Data
    }
}
