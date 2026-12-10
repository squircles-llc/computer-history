import CoreText
import CoreVideo
import Foundation
import Vision

/// Reads the text of frames for `TextIndexer`.
nonisolated protocol TextReader: Sendable {
    /// Whether languages beyond English are read.
    var usesAdditionalLanguages: Bool { get set }
    /// Gets ready to read with the languages set, before the first frame.
    func prepare() async throws
    func recognize(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> FrameContent
    /// Reads a frame decoded from its chunk.
    func recognize(_ image: CGImage) async throws -> FrameContent
}

/// Finds the text in a captured frame, with Vision.
nonisolated struct TextRecognizer: TextReader {
    /// Recognizes languages beyond English at some cost in speed.
    var usesAdditionalLanguages = false

    /// The text a line of the sample image says.
    static let sampleText = "Ready to read"

    struct NotReady: LocalizedError {
        var errorDescription: String? { "Vision did not read the sample line" }
    }

    /// Has Vision get its models ready, by reading a sample line of text. Vision loads a
    /// model when a recognition first needs it: the one that finds lines for any image, the
    /// one that reads them only once a line is found, so an image without text leaves the
    /// second unloaded. The first time a build of the app uses a model, Vision also has it
    /// compiled for the Neural Engine, which takes from a few seconds to a minute while
    /// other work keeps the Neural Engine busy. Throws `NotReady` when the line was not read.
    func prepare() async throws {
        let lines = content(of: try await request.perform(on: Self.sampleImage)).lines
        guard lines.contains(where: { $0.text == Self.sampleText }) else { throw NotReady() }
    }

    private static let sampleImage: CGImage = {
        let width = 512, height = 96
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, 40, nil)!
        let text = NSAttributedString(string: sampleText, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        context.setFillColor(gray: 0, alpha: 1)
        context.textPosition = CGPoint(x: 24, y: 32)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return context.makeImage()!
    }()

    func recognize(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> FrameContent {
        // Vision only reads the buffer, which nothing mutates once it has been captured.
        let buffer = pixelBuffer.withUnsafeBuffer { UnsafeBuffer(value: $0) }
        return content(of: try await request.perform(on: buffer.value))
    }

    func recognize(_ image: CGImage) async throws -> FrameContent {
        content(of: try await request.perform(on: image))
    }

    private var request: RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = usesAdditionalLanguages
        return request
    }

    private func content(of observations: [RecognizedTextObservation]) -> FrameContent {
        FrameContent(lines: observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            // Vision's origin is the bottom-left corner; the library stores top-left.
            let box = observation.boundingBox.cgRect
            let text = candidate.string.replacingOccurrences(of: "\n", with: " ")
            return FrameContent.Line(
                text: text, box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
            )
        })
    }
}

/// Carries a pixel buffer that is only ever read across a concurrency boundary.
private nonisolated struct UnsafeBuffer: @unchecked Sendable {
    let value: CVPixelBuffer
}
