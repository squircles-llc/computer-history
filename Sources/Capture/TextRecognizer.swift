import CoreVideo
import Vision

/// Finds the text in a captured frame.
nonisolated struct TextRecognizer: Sendable, Equatable {
    /// Recognizes languages beyond English at some cost in speed.
    var usesAdditionalLanguages = false

    /// Has Vision get its models ready, by recognizing the text of a blank image. Vision
    /// does this at its first recognition in a process, and the first time a new build of
    /// the app recognizes text it also compiles them for the Neural Engine, which takes
    /// from a few seconds to half a minute.
    func prepare() async throws {
        _ = try await request.perform(on: Self.blankImage)
    }

    private static let blankImage: CGImage = {
        let width = 256, height = 64
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }()

    func recognize(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> FrameContent {
        // Vision only reads the buffer, which nothing mutates once it has been captured.
        let buffer = pixelBuffer.withUnsafeBuffer { UnsafeBuffer(value: $0) }
        return content(of: try await request.perform(on: buffer.value))
    }

    /// Recognizes the text of a frame decoded from its chunk.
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
