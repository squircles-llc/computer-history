import CoreGraphics
import CoreVideo
import Foundation
import VideoToolbox

/// A picture held as rows of pixels of four bytes, top row first: three colors and a byte that is not used.
nonisolated struct PixelImage: Sendable {
    /// The place of the colors in a pixel's bytes.
    enum ChannelOrder: Sendable {
        /// Red, green, blue: what the models take, and what a resized picture has.
        case redFirst
        /// Blue, green, red: how the system holds the pixels of a frame.
        case blueFirst
    }

    /// The pixels cannot be read where they are: the image is not 8 bits a color in 32 bits a pixel, red or blue first.
    struct UnknownLayout: Error {}

    let width: Int
    let height: Int
    /// The bytes from the start of one row to the start of the next: four for each pixel, and whatever the system
    /// keeps after them.
    let bytesPerRow: Int
    let order: ChannelOrder
    let bytes: Data

    /// A picture of rows without anything between them, red first.
    init(width: Int, height: Int, bytes: [UInt8]) {
        precondition(bytes.count == width * height * 4)
        self.width = width
        self.height = height
        bytesPerRow = width * 4
        order = .redFirst
        self.bytes = Data(bytes)
    }

    /// The pixels of a captured frame, whatever its pixel format, as the system makes them 32 bits a pixel: the frame
    /// is converted once, and the bytes it gives are read where they are. A frame is 59 MB on a 5K display; putting
    /// its bytes in another order or in another place would be a second pass over them.
    init(_ pixelBuffer: CVReadOnlyPixelBuffer) throws {
        var image: CGImage?
        // The buffer is only read, and nothing mutates it once it has been captured.
        let status = pixelBuffer.withUnsafeBuffer { VTCreateCGImageFromCVPixelBuffer($0, options: nil, imageOut: &image) }
        guard status == noErr, let image else { throw CocoaError(.coderInvalidValue) }
        try self.init(image)
    }

    /// The pixels of an image, its own bytes with no value changed. The image is not drawn: drawing a full-size image
    /// makes Core Graphics keep a decoded copy of it, and it holds on to the address space of the last 32 of them.
    init(_ image: CGImage) throws {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.colorSpace?.model == .rgb, image.bytesPerRow.isMultiple(of: 4) else {
            throw UnknownLayout()
        }
        let colorsComeLast = [CGImageAlphaInfo.premultipliedFirst, .first, .noneSkipFirst].contains(image.alphaInfo)
        let colorsComeFirst = [CGImageAlphaInfo.premultipliedLast, .last, .noneSkipLast].contains(image.alphaInfo)
        switch image.byteOrderInfo {
        // The 32 bits of a pixel are stored lowest byte first, so colors that come last in them come first in memory, blue first.
        case .order32Little where colorsComeLast: order = .blueFirst
        case .orderDefault where colorsComeFirst, .order32Big where colorsComeFirst: order = .redFirst
        default: throw UnknownLayout()
        }
        guard let data = image.dataProvider?.data as Data?, data.count >= image.bytesPerRow * (image.height - 1) + image.width * 4 else {
            throw CocoaError(.coderInvalidValue)
        }
        width = image.width
        height = image.height
        bytesPerRow = image.bytesPerRow
        bytes = data
    }
}
