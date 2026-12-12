import CoreGraphics
import CoreVideo
import Testing
@testable import App

/// Which tiles of a frame differ from the frame read before it.
struct PixelChangesTests {
    private let tiles = RecognitionTiles(pixelWidth: 5120, pixelHeight: 2880).tiles.map(\.rect)

    /// A frame, 32-bit BGRA, white, with a square of `value` in each channel at `square`
    /// (pixels, top-left origin).
    private func frame(width: Int = 5120, height: Int = 2880, square: CGRect? = nil, value: UInt8 = 50) -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!, bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        memset(base, 255, bytesPerRow * height)
        if let square {
            for y in Int(square.minY)..<Int(square.maxY) {
                memset(base + y * bytesPerRow + Int(square.minX) * 4, Int32(value), Int(square.width) * 4)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    @Test func theSameFrameChangesNoTile() {
        #expect(PixelChanges.changed(tiles, from: frame(), to: frame(), tolerance: 0) == Array(repeating: false, count: 6))
    }

    /// A change in the top-left corner is in the first tile only; one in the middle of the
    /// top edge is in the overlap of the first two.
    @Test func aChangeIsInTheTilesThatHoldIt() {
        let corner = PixelChanges.changed(tiles, from: frame(), to: frame(square: CGRect(x: 10, y: 10, width: 10, height: 10)), tolerance: 0)
        #expect(corner == [true, false, false, false, false, false])
        let overlap = PixelChanges.changed(tiles, from: frame(), to: frame(square: CGRect(x: 1800, y: 10, width: 10, height: 10)), tolerance: 0)
        #expect(overlap == [true, true, false, false, false, false])
    }

    /// Within the tolerance, as the encoder's error, a tile has not changed.
    @Test func aDifferenceWithinTheToleranceIsNoChange() {
        let square = CGRect(x: 10, y: 10, width: 10, height: 10)
        let faint = frame(square: square, value: 245), dark = frame(square: square)
        #expect(PixelChanges.changed(tiles, from: frame(), to: faint, tolerance: 16) == Array(repeating: false, count: 6))
        #expect(PixelChanges.changed(tiles, from: frame(), to: faint, tolerance: 0)[0])
        #expect(PixelChanges.changed(tiles, from: frame(), to: dark, tolerance: 16)[0])
    }

    @Test func framesOfAnotherSizeChangeEveryTile() {
        #expect(PixelChanges.changed(tiles, from: frame(width: 1920, height: 1080), to: frame(), tolerance: 0) == Array(repeating: true, count: 6))
    }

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

    /// The pixel formats frames come in: as decoded from a chunk, and as captured.
    private static let formats = [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]

    /// The bytes past the end of a row belong to no pixel: in a frame whose width is no
    /// multiple of a vector's length, they are not compared, and the last pixel of the last row is.
    @Test(arguments: formats) func bytesPastTheEndOfARowAreNotCompared(format: OSType) {
        let width = 1002, height = 38, whole = [CGRect(x: 0, y: 0, width: 1, height: 1)]
        let old = TestPixels.buffer(width: width, height: height, format: format, value: 100)
        let planeCount = max(1, CVPixelBufferGetPlaneCount(old))
        for plane in 0..<planeCount {
            let new = TestPixels.buffer(width: width, height: height, format: format, value: 100)
            let layout = TestPixels.layout(of: new, plane: plane)
            // What a row of the plane holds of the frame: four bytes a pixel, or a byte a pixel, or two bytes for two pixels.
            let rowBytes = format == kCVPixelFormatType_32BGRA ? width * 4 : width
            #expect(layout.bytesPerRow > rowBytes)
            TestPixels.withBytes(of: new, plane: plane) { bytes in
                for row in 0..<layout.rows {
                    for index in rowBytes..<layout.bytesPerRow { bytes[row * layout.bytesPerRow + index] = 0 }
                }
            }
            #expect(PixelChanges.changed(whole, from: old, to: new, tolerance: 0) == [false])
            #expect(PixelChanges.changed(whole, from: old, to: new, tolerance: 16) == [false])
            let last = (layout.rows - 1) * layout.bytesPerRow + rowBytes - 1
            TestPixels.withBytes(of: new, plane: plane) { $0[last] = 116 }
            #expect(PixelChanges.changed(whole, from: old, to: new, tolerance: 16) == [false])
            #expect(PixelChanges.changed(whole, from: old, to: new, tolerance: 0) == [true])
            TestPixels.withBytes(of: new, plane: plane) { $0[last] = 117 }
            #expect(PixelChanges.changed(whole, from: old, to: new, tolerance: 16) == [true])
        }
    }

    /// Frames with a few bytes changed at random, regions drawn at random: a region has
    /// changed when a byte of a sample it touches is past the tolerance, in any plane.
    @Test(arguments: formats) func aRegionHasChangedWhenASampleItTouchesHas(format: OSType) {
        var generator = SeededGenerator(state: 2)
        let width = 202, height = 58, tolerance: UInt8 = 16
        let old = TestPixels.buffer(width: width, height: height, format: format, value: 100)
        // Each plane's samples in a row, rows, and bytes a sample.
        let planes = format == kCVPixelFormatType_32BGRA ? [(width, height, 4)] : [(width, height, 1), (width / 2, height / 2, 2)]
        for _ in 0..<200 {
            let new = TestPixels.buffer(width: width, height: height, format: format, value: 100)
            // Where a byte is past the tolerance: plane, column and row of its sample.
            var past: [(plane: Int, column: Int, row: Int)] = []
            for _ in 0..<Int.random(in: 0...3, using: &generator) {
                let plane = Int.random(in: 0..<planes.count, using: &generator)
                let (columns, rows, bytesPerSample) = planes[plane]
                let column = Int.random(in: 0..<columns, using: &generator), row = Int.random(in: 0..<rows, using: &generator)
                let delta = [16, 17].randomElement(using: &generator)!
                TestPixels.withBytes(of: new, plane: plane) { bytes in
                    let index = row * TestPixels.layout(of: new, plane: plane).bytesPerRow + column * bytesPerSample + Int.random(in: 0..<bytesPerSample, using: &generator)
                    bytes[index] = UInt8(100 + (Bool.random(using: &generator) ? delta : -delta))
                }
                if delta > Int(tolerance) { past.append((plane, column, row)) }
            }
            let regions = (0..<8).map { _ in
                let x = Double.random(in: 0..<1, using: &generator), y = Double.random(in: 0..<1, using: &generator)
                return CGRect(x: x, y: y, width: Double.random(in: 0...(1 - x), using: &generator), height: Double.random(in: 0...(1 - y), using: &generator))
            }
            let expected = regions.map { region in
                past.contains { change in
                    let (columns, rows, _) = planes[change.plane]
                    // The sample's own square of the frame meets the region.
                    return Double(change.column + 1) / Double(columns) > region.minX && Double(change.column) / Double(columns) < region.maxX
                        && Double(change.row + 1) / Double(rows) > region.minY && Double(change.row) / Double(rows) < region.maxY
                }
            }
            #expect(PixelChanges.changed(regions, from: old, to: new, tolerance: tolerance) == expected)
        }
    }
}
