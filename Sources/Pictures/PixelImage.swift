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
        self.init(image)
    }

    init(_ image: CGImage) {
        width = image.width
        height = image.height
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        // The context takes the image's own color space when it can, so that drawing changes no value.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// The picture at half size: each pixel is the mean of two by two pixels.
    func halved() -> PixelImage {
        let newWidth = width / 2, newHeight = height / 2
        var result = [UInt8](repeating: 255, count: newWidth * newHeight * 4)
        bytes.withUnsafeBufferPointer { source in
            for row in 0..<newHeight {
                let upper = source.baseAddress! + (row * 2) * width * 4, lower = upper + width * 4
                for column in 0..<newWidth {
                    for channel in 0..<3 {
                        let at = column * 8 + channel
                        result[(row * newWidth + column) * 4 + channel] = UInt8((Int(upper[at]) + Int(upper[at + 4]) + Int(lower[at]) + Int(lower[at + 4]) + 2) >> 2)
                    }
                }
            }
        }
        return PixelImage(width: newWidth, height: newHeight, bytes: result)
    }

    /// A 32BGRA pixel buffer with the same pixels, the type the Core ML models take for an image input.
    func makePixelBuffer() -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &made)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeBufferPointer { source in
            for row in 0..<height {
                let target = base + row * rowBytes
                let from = source.baseAddress! + row * width * 4
                for column in 0..<width {
                    target[column * 4] = from[column * 4 + 2]
                    target[column * 4 + 1] = from[column * 4 + 1]
                    target[column * 4 + 2] = from[column * 4]
                    target[column * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }
}
