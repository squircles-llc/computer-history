import CoreVideo
import Foundation

/// Pixel buffers whose bytes a test sets one by one, for what compares the pixels of frames.
enum TestPixels {
    /// A buffer of `format` with every byte of every plane set to `value`, the bytes past the
    /// end of each row too. Rows are 64 bytes apart or a multiple of it, so a width that is
    /// not one leaves bytes past the end of each row.
    static func buffer(width: Int, height: Int, format: OSType = kCVPixelFormatType_32BGRA, value: UInt8 = 255) -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferBytesPerRowAlignmentKey: 64] as CFDictionary, &made)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!, Int32(value), CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
            }
        } else {
            memset(CVPixelBufferGetBaseAddress(buffer)!, Int32(value), CVPixelBufferGetBytesPerRow(buffer) * height)
        }
        return buffer
    }

    /// How many bytes a row of a plane takes, with those past its end, and how many rows the plane has.
    static func layout(of buffer: CVPixelBuffer, plane: Int = 0) -> (bytesPerRow: Int, rows: Int) {
        CVPixelBufferIsPlanar(buffer)
            ? (CVPixelBufferGetBytesPerRowOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane))
            : (CVPixelBufferGetBytesPerRow(buffer), CVPixelBufferGetHeight(buffer))
    }

    /// Gives `body` the bytes of a plane, row after row, with those past the end of each row, to read and set.
    static func withBytes<Result>(of buffer: CVPixelBuffer, plane: Int = 0, _ body: (UnsafeMutableRawBufferPointer) -> Result) -> Result {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let layout = layout(of: buffer, plane: plane)
        let base = CVPixelBufferIsPlanar(buffer) ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane)! : CVPixelBufferGetBaseAddress(buffer)!
        return body(UnsafeMutableRawBufferPointer(start: base, count: layout.bytesPerRow * layout.rows))
    }
}
