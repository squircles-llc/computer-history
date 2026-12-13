import Foundation

/// Pixels of an image of a display: rows from the top, each pixel 32 bits, blue, green, red
/// and a fourth byte.
nonisolated protocol ScreenPixels: AnyObject {
    /// Whether the source supplies alpha. Its absence means opaque.
    var hasAlpha: Bool { get }
    var width: Int { get }
    var height: Int { get }
    var bytesPerRow: Int { get }
    /// The bytes, valid only inside `body`.
    func withPixels<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result
}

nonisolated extension ScreenPixels {
    /// A skipped fourth byte in a little-endian pixel means fully opaque.
    var opaqueMask: UInt32 { hasAlpha ? 0 : 0xff00_0000 }

    /// A change of format or a different fill for unused bytes can make every
    /// word in a row differ. Settle those rows without bisecting them down to pixels.
    static func samePixels(
        _ old: UnsafeRawPointer, _ new: UnsafeRawPointer, width: Int, oldMask: UInt32, newMask: UInt32
    ) -> Bool {
        if oldMask == newMask {
            if memcmp(old, new, width * 4) == 0 { return true }
            if oldMask == 0 { return false }
        }
        // A shared mask lets us discard unused bytes once per row instead
        // of twice per pixel. Only a change of layout needs two masks.
        let common = oldMask & newMask
        func difference(at x: Int) -> SIMD4<UInt32> {
            let a = old.loadUnaligned(fromByteOffset: x * 4, as: SIMD4<UInt32>.self)
            let b = new.loadUnaligned(fromByteOffset: x * 4, as: SIMD4<UInt32>.self)
            if oldMask == newMask { return a ^ b }
            return (a | oldMask) ^ (b | newMask)
        }
        // Changed rows commonly differ from their first pixel. For a
        // mostly identical row, combine differences before checking the lanes.
        if width >= 4, difference(at: 0) & ~common != .zero { return false }
        var x = 0
        var differences = SIMD4<UInt32>.zero
        while x + 16 <= width {
            let first = difference(at: x) | difference(at: x + 4)
            let last = difference(at: x + 8) | difference(at: x + 12)
            differences |= first | last
            x += 16
        }
        if differences & ~common != .zero { return false }
        while x < width {
            let a = old.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self)
            let b = new.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self)
            if (a | oldMask) != (b | newMask) { return false }
            x += 1
        }
        return true
    }
}
