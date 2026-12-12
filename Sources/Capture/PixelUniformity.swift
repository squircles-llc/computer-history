import CoreGraphics
import CoreVideo
import Foundation

/// Which parts of a frame are of one color throughout, so that nothing can be read in them.
nonisolated enum PixelUniformity {
    /// For each region, a unit rectangle with a top-left origin, whether every pixel of it
    /// has the same value, bit for bit: in each plane, every sample of the region and of one
    /// sample around it inside the frame, since a pixel at the region's edge is made from the
    /// samples next to it where color is stored for four pixels at once. None is uniform when
    /// the format is one this does not compare or the pixels cannot be looked at: in doubt a
    /// region counts as holding something.
    static func isUniform(_ regions: [CGRect], of buffer: CVPixelBuffer) -> [Bool] {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return regions.map { _ in false } }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let planes = PixelPlane.planes(of: buffer) else { return regions.map { _ in false } }
        return regions.map { region in
            planes.allSatisfy { plane in
                let bytes = plane.bytes(of: region, margin: 1)
                guard let top = bytes.rows.first, bytes.count > 0 else { return false }
                let first = plane.row(top, from: bytes.start)
                // A row holds one value when it is the same as itself a sample further on, and
                // the region does when every row is the first one.
                guard memcmp(first, first + plane.bytesPerSample, bytes.count - plane.bytesPerSample) == 0 else { return false }
                return bytes.rows.dropFirst().allSatisfy { memcmp(first, plane.row($0, from: bytes.start), bytes.count) == 0 }
            }
        }
    }
}
