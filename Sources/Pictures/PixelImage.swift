import CoreVideo
import Foundation

/// A picture held as rows of pixels of four bytes, top row first: three colors and a byte that is not used.
nonisolated struct PixelImage: Sendable {
    /// The place of the colors in a pixel's bytes.
    enum ChannelOrder: Sendable {
        /// Red, green, blue: what the models take, and what a resized picture has.
        case redFirst
        /// Blue, green, red: how the system holds the pixels of a frame.
        case blueFirst
    }

    /// The pixels cannot be read where they are: the frame is not 8 bits a color in 32 bits a pixel, blue first.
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

    /// The pixels of a frame decoded from its chunk (`ChunkFrames`), read where the system holds them, which stay there,
    /// locked for reading, for as long as `bytes` does: a frame is 59 MB on a 5K display, and a copy of each would stay
    /// in the app's memory after it.
    init(_ pixelBuffer: CVReadOnlyPixelBuffer) throws {
        // The buffer is only read, and nothing mutates it once it has been decoded.
        nonisolated(unsafe) var buffer: CVPixelBuffer?
        pixelBuffer.withUnsafeBuffer { buffer = $0 }
        nonisolated(unsafe) let held = buffer!
        guard CVPixelBufferGetPixelFormatType(held) == kCVPixelFormatType_32BGRA else { throw UnknownLayout() }
        let status = CVPixelBufferLockBaseAddress(held, .readOnly)
        guard status == kCVReturnSuccess, let base = CVPixelBufferGetBaseAddress(held) else { throw CocoaError(.coderInvalidValue) }
        width = CVPixelBufferGetWidth(held)
        height = CVPixelBufferGetHeight(held)
        bytesPerRow = CVPixelBufferGetBytesPerRow(held)
        order = .blueFirst
        bytes = Data(bytesNoCopy: base, count: bytesPerRow * height, deallocator: .custom { _, _ in
            CVPixelBufferUnlockBaseAddress(held, .readOnly)
        })
    }
}
