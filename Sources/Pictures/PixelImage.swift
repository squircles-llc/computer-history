import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import VideoToolbox

/// A picture held as 8-bit RGBA rows, top row first. The fourth byte is not used.
nonisolated struct PixelImage: Sendable {
    let width: Int
    let height: Int
    var bytes: [UInt8]

    init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    /// The pixels of a captured frame, whatever its pixel format.
    init(_ pixelBuffer: CVReadOnlyPixelBuffer) throws {
        var image: CGImage?
        // The buffer is only read, and nothing mutates it once it has been captured.
        let status = pixelBuffer.withUnsafeBuffer { VTCreateCGImageFromCVPixelBuffer($0, options: nil, imageOut: &image) }
        guard status == noErr, let image else { throw CocoaError(.coderInvalidValue) }
        try self.init(image)
    }

    /// The pixels of an image, converted straight from its own bytes. The image is not
    /// drawn: drawing a full-size image makes Core Graphics keep a decoded copy of it, and
    /// it holds on to the address space of the last 32 of them.
    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        // The image's own color space when it can be, so that converting changes no value.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        var format = vImage_CGImageFormat(
            bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: Unmanaged.passUnretained(space),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), version: 0, decode: nil, renderingIntent: .defaultIntent
        )
        let (width, height) = (width, height)
        let status = bytes.withUnsafeMutableBytes { buffer in
            var destination = vImage_Buffer(data: buffer.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
            return vImageBuffer_InitWithCGImage(&destination, &format, nil, image, vImage_Flags(kvImageNoAllocate))
        }
        guard status == kvImageNoError else { throw CocoaError(.coderInvalidValue) }
    }
}
