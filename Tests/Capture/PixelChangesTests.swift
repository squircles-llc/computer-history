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
}
