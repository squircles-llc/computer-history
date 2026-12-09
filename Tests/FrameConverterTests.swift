import CoreGraphics
import CoreVideo
import Testing
@testable import App

struct FrameConverterTests {
    /// The luma and chroma at a pixel of a 4:2:0 bi-planar buffer.
    private func sample(_ buffer: CVReadOnlyPixelBuffer, x: Int, y: Int) -> (luma: Int, blue: Int, red: Int) {
        buffer.withUnsafeBuffer { buffer in
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
            let chromaOffset = (y / 2) * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + (x / 2) * 2
            return (Int(luma[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x]), Int(chroma[chromaOffset]), Int(chroma[chromaOffset + 1]))
        }
    }

    @Test func aScreenImageBecomesVideoRangeRec709() throws {
        // Small images are where a converter left to itself would choose another matrix.
        let image = TestImages.screenImage(width: 320, height: 200) { context in
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 160, y: 0, width: 160, height: 100))
            context.setFillColor(.black)
            context.fill(CGRect(x: 0, y: 100, width: 160, height: 100))
        }
        let converter = FrameConverter()
        let buffer = try converter.pixelBuffer(from: ScreenImage(image))
        let (format, width, height) = buffer.withUnsafeBuffer {
            (CVPixelBufferGetPixelFormatType($0), CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0))
        }
        #expect(format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(width == 320 && height == 200)
        // Rec. 709, video range: black 16/128/128, white 235/128/128, red 63/102/240, blue 32/240/118.
        func isNear(_ found: (luma: Int, blue: Int, red: Int), _ wanted: (Int, Int, Int)) -> Bool {
            abs(found.luma - wanted.0) <= 1 && abs(found.blue - wanted.1) <= 1 && abs(found.red - wanted.2) <= 1
        }
        #expect(isNear(sample(buffer, x: 40, y: 40), (16, 128, 128)))
        #expect(isNear(sample(buffer, x: 240, y: 40), (235, 128, 128)))
        #expect(isNear(sample(buffer, x: 40, y: 150), (63, 102, 240)))
        #expect(isNear(sample(buffer, x: 240, y: 150), (32, 240, 118)))
        // A second image of the same size is converted from its own pixels, not from the first's.
        let green = try converter.pixelBuffer(from: ScreenImage(TestImages.screenImage(width: 320, height: 200) { context in
            context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        }))
        #expect(isNear(sample(green, x: 40, y: 150), (173, 42, 26)))
        // A second image of another size gets a buffer of its own size.
        let other = try converter.pixelBuffer(from: ScreenImage(TestImages.screenImage(width: 64, height: 48)))
        #expect(other.withUnsafeBuffer { CVPixelBufferGetWidth($0) } == 64)
    }

    @Test func anImageInAnotherLayoutIsRefused() throws {
        let context = CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        #expect(throws: ScreenImage.Failure.self) { try ScreenImage(context.makeImage()!) }
    }
}
