import CoreGraphics
import CoreVideo
import Testing
@testable import App

/// What changed between two frames, to the pixel, and what became of the lines of the earlier one.
struct FrameDamageTests {
    /// The pixel formats frames come in: as decoded from a chunk, and as captured.
    private static let formats = [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]

    /// A frame whose brightness at each pixel is `value(x, y)`, gray: in 4:2:0 the luma is the
    /// value and the color is neutral.
    private func frame(format: OSType, width: Int = 1024, height: Int = 768, _ value: (Int, Int) -> UInt8) -> CVPixelBuffer {
        let buffer = TestPixels.buffer(width: width, height: height, format: format, value: 128)
        let bytesPerSample = format == kCVPixelFormatType_32BGRA ? 4 : 1
        let rowBytes = TestPixels.layout(of: buffer).bytesPerRow
        TestPixels.withBytes(of: buffer) { bytes in
            for y in 0..<height {
                for x in 0..<width {
                    for byte in 0..<bytesPerSample { bytes[y * rowBytes + x * bytesPerSample + byte] = value(x, y) }
                }
            }
        }
        return buffer
    }

    /// A page of text-like texture: a stripe of eight pixels has a value that changes from
    /// stripe to stripe and from row to row of the content.
    private func texture(_ x: Int, _ row: Int) -> UInt8 {
        var hash = UInt32(truncatingIfNeeded: x / 8 &* 73_856_093 ^ row &* 19_349_663)
        hash ^= hash >> 13
        hash = hash &* 0x5bd1_e995
        return UInt8(truncatingIfNeeded: hash >> 7) | 0x10
    }

    private func page(format: OSType, scrolledBy offset: Int = 0, square: CGRect? = nil, squareValue: UInt8 = 0) -> CVPixelBuffer {
        frame(format: format) { x, y in
            if let square, square.contains(CGPoint(x: x, y: y)) { return squareValue }
            return texture(x, y + offset)
        }
    }

    @Test(arguments: formats) func theSameFrameHasNoDamage(format: OSType) throws {
        let line = CGRect(x: 100, y: 100, width: 300, height: 20)
        let damage = try #require(FrameDamage(from: page(format: format), to: page(format: format), lines: [line], tolerance: 0))
        #expect(damage.changes.isEmpty)
        #expect(damage.shift == 0)
        #expect(damage.fates == [.inPlace])
    }

    /// A change is known to the pixel, a box in each cell it touches, and only the line on it is lost.
    @Test(arguments: formats) func aChangeIsKnownToThePixel(format: OSType) throws {
        let square = CGRect(x: 100, y: 200, width: 40, height: 30)
        let onIt = CGRect(x: 90, y: 205, width: 200, height: 20), elsewhere = CGRect(x: 400, y: 500, width: 200, height: 20)
        let damage = try #require(FrameDamage(from: page(format: format), to: page(format: format, square: square), lines: [onIt, elsewhere], tolerance: 0))
        #expect(damage.changes.count == 4)
        #expect(damage.changes.reduce(CGRect.null) { $0.union($1) } == square)
        #expect(damage.fates == [.lost, .inPlace])
    }

    /// Within the tolerance, as the encoder's error, nothing changed.
    @Test(arguments: formats) func aDifferenceWithinTheToleranceIsNoChange(format: OSType) throws {
        let old = frame(format: format) { _, _ in 200 }
        let faint = frame(format: format) { x, y in x < 50 && y < 50 ? 216 : 200 }
        let strong = frame(format: format) { x, y in x < 50 && y < 50 ? 217 : 200 }
        #expect(try #require(FrameDamage(from: old, to: faint, lines: [], tolerance: 16)).changes.isEmpty)
        let square = CGRect(x: 0, y: 0, width: 50, height: 50)
        #expect(try #require(FrameDamage(from: old, to: faint, lines: [], tolerance: 0)).changes.reduce(CGRect.null) { $0.union($1) } == square)
        #expect(try #require(FrameDamage(from: old, to: strong, lines: [], tolerance: 16)).changes.reduce(CGRect.null) { $0.union($1) } == square)
    }

    /// A page scrolled up by 64 rows is a move: its lines that are still on screen moved, and
    /// only the strip that came into view at the bottom changed.
    @Test(arguments: formats) func aScrollIsAMove(format: OSType) throws {
        let staying = CGRect(x: 100, y: 300, width: 400, height: 20), leaving = CGRect(x: 100, y: 10, width: 400, height: 20)
        let damage = try #require(FrameDamage(from: page(format: format), to: page(format: format, scrolledBy: 64), lines: [staying, leaving], tolerance: 0))
        #expect(damage.shift == 64)
        #expect(damage.fates == [.moved, .lost])
        #expect(!damage.changes.isEmpty)
        #expect(damage.changes.allSatisfy { $0.minY >= Double(768 - 64) })
    }

    /// Of two lines that look alike, a scroll by their distance leaves the second where the
    /// first was: which of them stands there is not known, so the first is read again, and
    /// the second moved.
    @Test(arguments: formats) func linesThatLookAlikeAreNotTakenForEachOther(format: OSType) throws {
        func content(_ x: Int, _ row: Int) -> UInt8 {
            (192..<228).contains(row) || (256..<292).contains(row) ? texture(x, 5000 + (row - 192) % 64) : texture(x, row)
        }
        let first = CGRect(x: 100, y: 200, width: 400, height: 20), second = CGRect(x: 100, y: 264, width: 400, height: 20)
        let damage = try #require(FrameDamage(
            from: frame(format: format) { content($0, $1) }, to: frame(format: format) { content($0, $1 + 64) }, lines: [first, second], tolerance: 0
        ))
        #expect(damage.shift == 64)
        #expect(damage.fates == [.lost, .moved])
    }

    /// In a captured frame color is kept for four pixels at once: a change of color alone is a change.
    @Test func aChangeOfColorAloneIsAChange() throws {
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let old = page(format: format), new = page(format: format)
        TestPixels.withBytes(of: new, plane: 1) { bytes in
            bytes[100 * TestPixels.layout(of: new, plane: 1).bytesPerRow + 300 * 2] = 30
        }
        let damage = try #require(FrameDamage(from: old, to: new, lines: [], tolerance: 0))
        #expect(damage.changes == [CGRect(x: 600, y: 200, width: 2, height: 2)])
    }

    @Test func framesOfAnotherSizeOrFormatAreNotCompared() {
        let format = kCVPixelFormatType_32BGRA
        #expect(FrameDamage(from: frame(format: format, width: 640, height: 480) { _, _ in 0 }, to: page(format: format), lines: [], tolerance: 0) == nil)
        #expect(FrameDamage(from: page(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), to: page(format: format), lines: [], tolerance: 0) == nil)
    }

    /// The bytes past the end of a row belong to no pixel: in a frame whose width is no
    /// multiple of a vector's length, they are not compared, and the last pixel of the last row is.
    @Test(arguments: formats) func bytesPastTheEndOfARowAreNotCompared(format: OSType) throws {
        let width = 1002, height = 38
        let old = TestPixels.buffer(width: width, height: height, format: format, value: 100)
        for plane in 0..<max(1, CVPixelBufferGetPlaneCount(old)) {
            let new = TestPixels.buffer(width: width, height: height, format: format, value: 100)
            let layout = TestPixels.layout(of: new, plane: plane)
            let rowBytes = format == kCVPixelFormatType_32BGRA ? width * 4 : width
            TestPixels.withBytes(of: new, plane: plane) { bytes in
                for row in 0..<layout.rows {
                    for index in rowBytes..<layout.bytesPerRow { bytes[row * layout.bytesPerRow + index] = 0 }
                }
            }
            #expect(try #require(FrameDamage(from: old, to: new, lines: [], tolerance: 0)).changes.isEmpty)
            TestPixels.withBytes(of: new, plane: plane) { $0[(layout.rows - 1) * layout.bytesPerRow + rowBytes - 1] = 117 }
            let changes = try #require(FrameDamage(from: old, to: new, lines: [], tolerance: 16)).changes
            #expect(changes.count == 1 && changes[0].maxX == Double(width) && changes[0].maxY == Double(height))
        }
    }
}
