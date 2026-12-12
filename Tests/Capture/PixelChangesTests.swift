import CoreGraphics
import CoreVideo
import Testing
@testable import App

/// Whether bytes of a frame differ from an earlier frame's, beyond a tolerance.
struct PixelChangesTests {
    /// Whether a byte of `new` is further than `tolerance` from the byte of `old`, one byte at a time.
    private func byteByByte(_ old: [UInt8], _ new: [UInt8], tolerance: UInt8) -> Bool {
        zip(old, new).contains { abs(Int($0) - Int($1)) > Int(tolerance) }
    }

    private func differs(_ old: [UInt8], _ new: [UInt8], tolerance: UInt8) -> Bool {
        old.withUnsafeBytes { old in
            new.withUnsafeBytes { new in
                // An empty array has no address; nothing is read at this one.
                let nowhere = UnsafeRawPointer(bitPattern: 16)!
                return PixelChanges.differs(old.baseAddress ?? nowhere, new.baseAddress ?? nowhere, count: old.count, tolerance: tolerance)
            }
        }
    }

    /// Rows of every length up to a few times sixty-four bytes, with some bytes near the
    /// tolerance from the earlier row's: vectors of bytes at a time decide as one byte at a
    /// time does.
    @Test func bytesComparedInVectorsDecideAsOneByOne() {
        var generator = SeededGenerator(state: 1)
        var changes = 0
        for _ in 0..<4_000 {
            let count = Int.random(in: 0...200, using: &generator)
            let tolerance = [0, 1, 15, 16, 17, 127, 128, 254, 255].randomElement(using: &generator)!
            let old = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
            // Few bytes differ, and of those few are past the tolerance, so both answers come up.
            let reach = Int(tolerance) + (Bool.random(using: &generator) ? 1 : 0)
            let new = old.map { byte in
                Int.random(in: 0..<16, using: &generator) == 0 ? UInt8(clamping: Int(byte) + Int.random(in: -reach...reach, using: &generator)) : byte
            }
            let expected = byteByByte(old, new, tolerance: UInt8(tolerance))
            #expect(differs(old, new, tolerance: UInt8(tolerance)) == expected, "\(count) bytes, tolerance \(tolerance)")
            if expected { changes += 1 }
        }
        #expect((400...3_600).contains(changes))
    }

    /// One byte that differs, at every place of rows whose lengths are around whole vectors
    /// of sixteen and of sixty-four bytes, upwards and downwards: by the tolerance it is no
    /// change, by one more it is.
    @Test func aByteAtTheToleranceIsNoChangeAndOnePastItIsAtEveryPlace() {
        let places = [1, 2, 15, 16, 17, 31, 32, 33, 63, 64, 65, 79, 80, 81, 127, 128, 129, 145].flatMap { count in (0..<count).map { (count: count, place: $0) } }
        for tolerance in [0, 1, 16, 127, 254] as [UInt8] {
            for (count, place) in places {
                for (value, sign) in [(0, 1), (255, -1), (128, 1), (128, -1)] where Int(tolerance) + 1 <= (sign > 0 ? 255 - value : value) {
                    let old = [UInt8](repeating: UInt8(value), count: count)
                    var atTolerance = old, pastIt = old
                    atTolerance[place] = UInt8(value + sign * Int(tolerance))
                    pastIt[place] = UInt8(value + sign * (Int(tolerance) + 1))
                    #expect(!differs(old, atTolerance, tolerance: tolerance), "\(count) bytes, place \(place), tolerance \(tolerance)")
                    #expect(differs(old, pastIt, tolerance: tolerance), "\(count) bytes, place \(place), tolerance \(tolerance)")
                    #expect(differs(pastIt, old, tolerance: tolerance), "\(count) bytes, place \(place), tolerance \(tolerance)")
                }
            }
        }
        // The widest difference there is, against the widest tolerance.
        #expect(differs([0], [255], tolerance: 254))
        #expect(!differs([0], [255], tolerance: 255))
        #expect(!differs([UInt8](repeating: 0, count: 33), [UInt8](repeating: 255, count: 33), tolerance: 255))
    }
}
