import CoreGraphics
import CoreVideo
import Foundation
import simd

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
        guard CVPixelBufferGetPixelFormatType(old) == CVPixelBufferGetPixelFormatType(new),
              CVPixelBufferGetWidth(old) == CVPixelBufferGetWidth(new), CVPixelBufferGetHeight(old) == CVPixelBufferGetHeight(new)
        else { return regions.map { _ in true } }
        CVPixelBufferLockBaseAddress(old, .readOnly)
        CVPixelBufferLockBaseAddress(new, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(new, .readOnly)
            CVPixelBufferUnlockBaseAddress(old, .readOnly)
        }
        guard let oldPlanes = PixelPlane.planes(of: old), let newPlanes = PixelPlane.planes(of: new) else { return regions.map { _ in true } }
        return regions.map { region in
            zip(oldPlanes, newPlanes).contains { oldPlane, newPlane in
                let bytes = newPlane.bytes(of: region)
                return bytes.rows.contains { row in
                    let oldRow = oldPlane.row(row, from: bytes.start), newRow = newPlane.row(row, from: bytes.start)
                    // Most rows are the same, or differ only by the encoder's error.
                    guard memcmp(oldRow, newRow, bytes.count) != 0 else { return false }
                    return tolerance == 0 || differs(oldRow, newRow, count: bytes.count, tolerance: tolerance)
                }
            }
        }
    }

    /// Whether one of `count` bytes at `new` is further than `tolerance` from the byte at
    /// `old`, by the largest of their absolute differences: of four vectors of sixteen bytes
    /// at a time, then of one vector at a time, then of the bytes left over one by one. A row
    /// of a decoded frame that is not the earlier one's bit for bit is mostly within the
    /// tolerance to its end, so nearly every byte of it is looked at.
    ///
    /// The vectors go through the functions of the `simd` module, which the compiler turns
    /// into the processor's own instructions (on Apple silicon Neon's absolute difference,
    /// maximum and maximum across a vector). The standard library's `pointwiseMax`,
    /// `pointwiseMin` and `max()` are calls, and took over five times as long.
    static func differs(_ old: UnsafeRawPointer, _ new: UnsafeRawPointer, count: Int, tolerance: UInt8) -> Bool {
        func differences(at index: Int) -> SIMD16<UInt8> {
            let u = old.loadUnaligned(fromByteOffset: index, as: SIMD16<UInt8>.self), v = new.loadUnaligned(fromByteOffset: index, as: SIMD16<UInt8>.self)
            return simd_max(u, v) &- simd_min(u, v)
        }
        var index = 0
        while index + 64 <= count {
            let largest = simd_max(
                simd_max(differences(at: index), differences(at: index + 16)), simd_max(differences(at: index + 32), differences(at: index + 48))
            )
            if simd_reduce_max(largest) > tolerance { return true }
            index += 64
        }
        while index + 16 <= count {
            if simd_reduce_max(differences(at: index)) > tolerance { return true }
            index += 16
        }
        while index < count {
            let u = old.load(fromByteOffset: index, as: UInt8.self), v = new.load(fromByteOffset: index, as: UInt8.self)
            if (u > v ? u - v : v - u) > tolerance { return true }
            index += 1
        }
        return false
    }
}
