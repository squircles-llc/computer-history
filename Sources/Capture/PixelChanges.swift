import CoreGraphics
import CoreVideo
import Foundation

/// Which parts of a frame differ from an earlier frame of the same display: frame
/// differencing, region by region, as damage tracking in remote display and compositing
/// (the dirty rectangles of RFB, RFC 6143) finds what must be drawn again.
///
/// A pixel differs when one of its values differs by more than `tolerance`. A frame just
/// captured is the last kept image with only the changed rows replaced, so its unchanged parts
/// are the same bit for bit and the tolerance is 0. A frame decoded from its chunk carries
/// the encoder's error, which differs from frame to frame where the screen did not change
/// (`ChunkFrames.decodingNoise`).
nonisolated enum PixelChanges {
    /// For each region, a unit rectangle with a top-left origin, whether a pixel of `new` in
    /// it differs from the pixel of `old`. All differ when the frames' sizes or pixel formats
    /// differ, or the format is one this does not compare.
    static func changed(_ regions: [CGRect], from old: CVPixelBuffer, to new: CVPixelBuffer, tolerance: UInt8) -> [Bool] {
        let format = CVPixelBufferGetPixelFormatType(new)
        guard CVPixelBufferGetPixelFormatType(old) == format,
              CVPixelBufferGetWidth(old) == CVPixelBufferGetWidth(new), CVPixelBufferGetHeight(old) == CVPixelBufferGetHeight(new),
              let planes = planes(of: format)
        else { return regions.map { _ in true } }
        CVPixelBufferLockBaseAddress(old, .readOnly)
        CVPixelBufferLockBaseAddress(new, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(new, .readOnly)
            CVPixelBufferUnlockBaseAddress(old, .readOnly)
        }
        return regions.map { region in
            planes.contains { plane in
                differs(in: region, plane: plane, old: old, new: new, tolerance: tolerance)
            }
        }
    }

    /// A plane of a pixel format: its index, or nil for a format of one plane, and how many bytes a sample of it takes.
    private struct Plane {
        let index: Int?
        let bytesPerSample: Int
    }

    private static func planes(of format: OSType) -> [Plane]? {
        switch format {
        case kCVPixelFormatType_32BGRA: [Plane(index: nil, bytesPerSample: 4)]
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            [Plane(index: 0, bytesPerSample: 1), Plane(index: 1, bytesPerSample: 2)]
        default: nil
        }
    }

    private static func differs(in region: CGRect, plane: Plane, old: CVPixelBuffer, new: CVPixelBuffer, tolerance: UInt8) -> Bool {
        func layout(_ buffer: CVPixelBuffer) -> (base: UnsafeMutableRawPointer?, bytesPerRow: Int, width: Int, height: Int) {
            guard let index = plane.index else {
                return (CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer), CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
            }
            return (
                CVPixelBufferGetBaseAddressOfPlane(buffer, index), CVPixelBufferGetBytesPerRowOfPlane(buffer, index),
                CVPixelBufferGetWidthOfPlane(buffer, index), CVPixelBufferGetHeightOfPlane(buffer, index)
            )
        }
        let a = layout(old), b = layout(new)
        guard let oldBase = a.base, let newBase = b.base else { return true }
        // The region's samples, rounded outwards.
        let x0 = max(0, Int((region.minX * Double(b.width)).rounded(.down))), x1 = min(b.width, Int((region.maxX * Double(b.width)).rounded(.up)))
        let y0 = max(0, Int((region.minY * Double(b.height)).rounded(.down))), y1 = min(b.height, Int((region.maxY * Double(b.height)).rounded(.up)))
        guard x0 < x1, y0 < y1 else { return false }
        let start = x0 * plane.bytesPerSample, count = (x1 - x0) * plane.bytesPerSample
        for y in y0..<y1 {
            let oldRow = oldBase + y * a.bytesPerRow + start, newRow = newBase + y * b.bytesPerRow + start
            // Most rows are the same, or differ only by the encoder's error.
            guard memcmp(oldRow, newRow, count) != 0 else { continue }
            if tolerance == 0 { return true }
            let oldBytes = UnsafeRawBufferPointer(start: oldRow, count: count), newBytes = UnsafeRawBufferPointer(start: newRow, count: count)
            for index in 0..<count {
                let u = oldBytes[index], v = newBytes[index]
                if (u > v ? u - v : v - u) > tolerance { return true }
            }
        }
        return false
    }
}
