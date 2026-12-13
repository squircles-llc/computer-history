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
        let kept = try KeptImage(ScreenImage(image))
        let buffer = try converter.pixelBuffer(from: kept)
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
        // The kept image written again with a second image is converted from the second's pixels.
        kept.replaceRows(with: try ScreenImage(TestImages.screenImage(width: 320, height: 200) { context in
            context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        }), among: 0..<200)
        let green = try converter.pixelBuffer(from: kept)
        #expect(isNear(sample(green, x: 40, y: 150), (173, 42, 26)))
        // The first frame's buffer still holds the first image.
        #expect(isNear(sample(buffer, x: 40, y: 150), (63, 102, 240)))
        // An image of another size gets a buffer of its own size.
        let other = try converter.pixelBuffer(from: KeptImage(ScreenImage(TestImages.screenImage(width: 64, height: 48))))
        #expect(other.withUnsafeBuffer { CVPixelBufferGetWidth($0) } == 64)
    }

    @Test func skippedBytesAreOpaqueBeforeColorMatching() throws {
        let converter = FrameConverter()
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = try #require(CGColorSpace(name: name))
            let explicit = try TestImages.screenPixels(.premultipliedFirst, fourth: 255, space: space)
            let reference = try converter.pixelBuffer(from: KeptImage(explicit))
            for fourth: UInt8 in [0, 120, 255] {
                let image = try TestImages.screenPixels(.noneSkipFirst, fourth: fourth, space: space)
                let buffer = try converter.pixelBuffer(from: KeptImage(image))
                for x in [0, image.width - 1] {
                    let wanted = sample(reference, x: x, y: 12)
                    let found = sample(buffer, x: x, y: 12)
                    #expect(found.luma == wanted.luma && found.blue == wanted.blue && found.red == wanted.red)
                }
            }
        }
    }

    @Test func anImageInAnotherLayoutIsRefused() throws {
        let context = CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        #expect(throws: ScreenImage.Failure.self) { try ScreenImage(context.makeImage()!) }
    }
}
