import AppKit
import CoreVideo
@testable import App

/// Makes pixel buffers that look like screen content, for exercising the capture path.
enum TestImages {
    /// A screen with the lines drawn on it, one under the other. The buffer carries the lines
    /// and where they stand, for `TestReader`.
    static func pixelBuffer(lines: [String], width: Int = 1920, height: Int = 1080) -> CVReadOnlyPixelBuffer {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black]
        var drawn: [FrameContent.Line] = []
        let buffer = pixelBuffer(width: width, height: height) { _ in
            for (index, line) in lines.enumerated() {
                let text = NSAttributedString(string: line, attributes: attributes)
                let origin = CGPoint(x: 120, y: CGFloat(height) - 160 - CGFloat(index) * 90)
                text.draw(at: origin)
                // The line's box as a unit rectangle with a top-left origin.
                let size = text.size()
                drawn.append(FrameContent.Line(text: line, box: CGRect(
                    x: origin.x / CGFloat(width), y: 1 - (origin.y + size.height) / CGFloat(height),
                    width: size.width / CGFloat(width), height: size.height / CGFloat(height)
                )))
            }
        }
        buffer.withUnsafeBuffer { CVBufferSetAttachment($0, linesKey, DrawnLines(drawn), .shouldNotPropagate) }
        return buffer
    }

    /// The lines `pixelBuffer(lines:)` drew on a buffer, or `nil` for a buffer it did not make.
    nonisolated static func lines(of buffer: CVReadOnlyPixelBuffer) -> [FrameContent.Line]? {
        buffer.withUnsafeBuffer { (CVBufferCopyAttachment($0, linesKey, nil) as? DrawnLines)?.lines }
    }

    private nonisolated static var linesKey: CFString { "TestImagesLines" as CFString }

    private nonisolated final class DrawnLines: NSObject, Sendable {
        let lines: [FrameContent.Line]
        init(_ lines: [FrameContent.Line]) { self.lines = lines }
    }

    /// A frame of one grey, which a decoded frame is told by.
    static func grey(_ level: Int, width: Int, height: Int) -> CVReadOnlyPixelBuffer {
        pixelBuffer(width: width, height: height) { context in
            context.setFillColor(CGColor(gray: CGFloat(level) / 255, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// The greys of the frames of a chunk's file, in its order: `count` of them, and one more
    /// when the file holds more.
    static func greys(ofChunkAt url: URL, count: Int) async throws -> [Int] {
        let frames = try await ChunkFrames(Array(0..<count + 1), ofChunkAt: url)
        var greys: [Int] = []
        while let frame = try await frames.next() { greys.append(grey(of: frame.pixelBuffer)) }
        return greys
    }

    /// The grey at the middle of a decoded frame of four bytes a pixel.
    static func grey(of frame: CVReadOnlyPixelBuffer) -> Int {
        frame.withUnsafeBuffer { buffer in
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let row = CVPixelBufferGetBaseAddress(buffer)!.advanced(by: CVPixelBufferGetBytesPerRow(buffer) * (CVPixelBufferGetHeight(buffer) / 2))
            return Int(row.load(fromByteOffset: CVPixelBufferGetWidth(buffer) / 2 * 4 + 1, as: UInt8.self))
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

    /// The width leaves two pixels beyond a 16-pixel span. The last can
    /// differ by one level of blue. Padding and unused bytes vary independently.
    nonisolated static func screenPixels(
        _ alpha: CGImageAlphaInfo, fourth: UInt8, padding: UInt8 = 0, menu: UInt8 = 28,
        lastBlue: UInt8 = 28, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    ) throws -> ScreenImage {
        let width = 34, height = 36, stride = width * 4 + 8
        var bytes = Data(repeating: padding, count: height * stride)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * stride + 4 * x
                bytes[i] = y < 4 ? menu : 28
                bytes[i + 1] = 56
                bytes[i + 2] = 84
                bytes[i + 3] = fourth
            }
        }
        bytes[(height - 1) * stride + 4 * (width - 1)] = lastBlue
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | alpha.rawValue)
        return try ScreenImage(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride, space: space,
            bitmapInfo: info, provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!)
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
