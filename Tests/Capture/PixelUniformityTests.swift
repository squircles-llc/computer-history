import CoreGraphics
import CoreVideo
import Testing
@testable import App

/// Which tiles of a frame are of one color, and so are not read.
struct PixelUniformityTests {
    /// A frame of 64 by 48 pixels and three regions of it, in pixels: one inside the frame,
    /// the whole frame, and one that ends at the frame's last row and column.
    private static let width = 64, height = 48
    private static let inner = CGRect(x: 16, y: 8, width: 24, height: 24)
    private static let whole = CGRect(x: 0, y: 0, width: 64, height: 48)
    private static let corner = CGRect(x: 40, y: 32, width: 24, height: 16)
    private static let regions = [inner, whole, corner].map {
        CGRect(x: $0.minX / Double(width), y: $0.minY / Double(height), width: $0.width / Double(width), height: $0.height / Double(height))
    }

    /// The samples of a plane a region is looked at in, by hand: the region's own, in
    /// samples of `step` pixels, and one sample around them inside the frame.
    private static func samples(of region: CGRect, step: Int) -> (columns: Range<Int>, rows: Range<Int>) {
        let columns = max(0, Int(region.minX) / step - 1)..<min(width / step, Int(region.maxX) / step + 1)
        let rows = max(0, Int(region.minY) / step - 1)..<min(height / step, Int(region.maxY) / step + 1)
        return (columns, rows)
    }

    @Test(arguments: [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange])
    func aFrameOfOneColorIsUniformEverywhere(format: OSType) {
        let buffer = TestPixels.buffer(width: Self.width, height: Self.height, format: format, value: 30)
        #expect(PixelUniformity.isUniform(Self.regions, of: buffer) == [true, true, true])
        #expect(PixelUniformity.isUniform([], of: buffer) == [])
    }

    /// Each byte of the frame in turn set one apart from the rest, every channel of every
    /// pixel, the last row and the last column too: a region is uniform only when the byte
    /// is of none of its samples and of none next to them.
    @Test func oneByteApartInADecodedFrameIsFoundInEveryRegionThatHoldsIt() {
        let buffer = TestPixels.buffer(width: Self.width, height: Self.height, value: 30)
        let bytesPerRow = TestPixels.layout(of: buffer).bytesPerRow
        for row in 0..<Self.height {
            for column in 0..<Self.width {
                for channel in 0..<4 {
                    let index = row * bytesPerRow + column * 4 + channel
                    TestPixels.withBytes(of: buffer) { $0[index] = 31 }
                    let expected = [Self.inner, Self.whole, Self.corner].map { region in
                        let samples = Self.samples(of: region, step: 1)
                        return !(samples.columns.contains(column) && samples.rows.contains(row))
                    }
                    #expect(PixelUniformity.isUniform(Self.regions, of: buffer) == expected, "row \(row), column \(column), channel \(channel)")
                    TestPixels.withBytes(of: buffer) { $0[index] = 30 }
                }
            }
        }
    }

    /// The same for a captured frame: each byte of the brightness plane, and each of the two
    /// bytes of each sample of the color plane, which is for four pixels, in turn.
    @Test func oneByteApartInACapturedFrameIsFoundInEveryRegionThatHoldsIt() {
        let buffer = TestPixels.buffer(width: Self.width, height: Self.height, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, value: 128)
        for (plane, step) in [(0, 1), (1, 2)] {
            let bytesPerRow = TestPixels.layout(of: buffer, plane: plane).bytesPerRow
            for row in 0..<Self.height / step {
                for column in 0..<Self.width / step {
                    for byte in 0..<step {
                        let index = row * bytesPerRow + column * step + byte
                        TestPixels.withBytes(of: buffer, plane: plane) { $0[index] = 129 }
                        let expected = [Self.inner, Self.whole, Self.corner].map { region in
                            let samples = Self.samples(of: region, step: step)
                            return !(samples.columns.contains(column) && samples.rows.contains(row))
                        }
                        #expect(PixelUniformity.isUniform(Self.regions, of: buffer) == expected, "plane \(plane), row \(row), column \(column), byte \(byte)")
                        TestPixels.withBytes(of: buffer, plane: plane) { $0[index] = 128 }
                    }
                }
            }
        }
    }

    /// Color and brightness are apart in a captured frame: a frame whose color samples all
    /// hold the same two bytes is of one color, whatever the two are, and one whose two
    /// color channels are swapped in a single sample is not.
    @Test func theTwoColorChannelsAreLookedAtApart() {
        let buffer = TestPixels.buffer(width: Self.width, height: Self.height, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, value: 128)
        let layout = TestPixels.layout(of: buffer, plane: 1)
        TestPixels.withBytes(of: buffer, plane: 1) { bytes in
            for row in 0..<layout.rows {
                for column in 0..<Self.width / 2 {
                    bytes[row * layout.bytesPerRow + column * 2] = 90
                    bytes[row * layout.bytesPerRow + column * 2 + 1] = 200
                }
            }
        }
        #expect(PixelUniformity.isUniform(Self.regions, of: buffer) == [true, true, true])
        TestPixels.withBytes(of: buffer, plane: 1) { bytes in
            let last = (layout.rows - 1) * layout.bytesPerRow + Self.width - 2
            bytes[last] = 200
            bytes[last + 1] = 90
        }
        #expect(PixelUniformity.isUniform(Self.regions, of: buffer) == [true, false, false])
    }

    /// The bytes past the end of a row belong to no pixel.
    @Test func bytesPastTheEndOfARowDoNotCount() {
        let buffer = TestPixels.buffer(width: 1002, height: 38, value: 30)
        let layout = TestPixels.layout(of: buffer)
        #expect(layout.bytesPerRow > 1002 * 4)
        TestPixels.withBytes(of: buffer) { bytes in
            for row in 0..<layout.rows {
                for index in 1002 * 4..<layout.bytesPerRow { bytes[row * layout.bytesPerRow + index] = 0 }
            }
        }
        #expect(PixelUniformity.isUniform([CGRect(x: 0, y: 0, width: 1, height: 1)], of: buffer) == [true])
    }

    /// In doubt a region holds something: a format that is not compared, and a region outside the frame.
    @Test func whatCannotBeLookedAtIsNotUniform() {
        let other = TestPixels.buffer(width: Self.width, height: Self.height, format: kCVPixelFormatType_32ARGB, value: 30)
        #expect(PixelUniformity.isUniform(Self.regions, of: other) == [false, false, false])
        let buffer = TestPixels.buffer(width: Self.width, height: Self.height, value: 30)
        #expect(PixelUniformity.isUniform([CGRect(x: 2, y: 2, width: 1, height: 1)], of: buffer) == [false])
    }

    /// The tiles of a 5K frame with one pixel apart at the very end of the last tile: only
    /// the last tile holds something.
    @Test func theLastPixelOfAFrameIsInItsLastTile() {
        let tiles = RecognitionTiles(pixelWidth: 5120, pixelHeight: 2880).tiles.map(\.rect)
        let buffer = TestPixels.buffer(width: 5120, height: 2880, value: 255)
        #expect(PixelUniformity.isUniform(tiles, of: buffer) == Array(repeating: true, count: 6))
        let layout = TestPixels.layout(of: buffer)
        TestPixels.withBytes(of: buffer) { $0[2879 * layout.bytesPerRow + 5119 * 4] = 254 }
        #expect(PixelUniformity.isUniform(tiles, of: buffer) == [true, true, true, true, true, false])
    }
}
