import AppKit
import CoreVideo

/// Makes pixel buffers that look like screen content, for exercising the capture path.
enum TestImages {
    static func pixelBuffer(lines: [String], width: Int = 1920, height: Int = 1080) -> CVReadOnlyPixelBuffer {
        pixelBuffer(width: width, height: height) { _ in
            for (index, line) in lines.enumerated() {
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black]
                NSAttributedString(string: line, attributes: attributes)
                    .draw(at: CGPoint(x: 120, y: CGFloat(height) - 160 - CGFloat(index) * 90))
            }
        }
    }

    /// A white screen with whatever `draw` adds, in a context whose origin is bottom-left.
    static func pixelBuffer(width: Int = 1920, height: Int = 1080, draw: (CGContext) -> Void) -> CVReadOnlyPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        let pixelBuffer = buffer!
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(context)
        NSGraphicsContext.restoreGraphicsState()
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return CVReadOnlyPixelBuffer(unsafeBuffer: pixelBuffer)
    }

    /// A screen image as the system gives one: 32-bit BGRA, white with whatever `draw` adds,
    /// in a context whose origin is bottom-left.
    nonisolated static func screenImage(width: Int = 400, height: Int = 300, draw: (CGContext) -> Void = { _ in }) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return context.makeImage()!
    }
}
