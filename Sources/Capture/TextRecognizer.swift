import CoreVideo
import Vision

/// Finds the text in a captured frame.
nonisolated struct TextRecognizer: Sendable {
    /// Recognizes languages beyond English at some cost in speed.
    var usesAdditionalLanguages = false

    func recognize(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> FrameContent {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = usesAdditionalLanguages
        // Vision only reads the buffer, which nothing mutates once it has been captured.
        let buffer = pixelBuffer.withUnsafeBuffer { UnsafeBuffer(value: $0) }
        let observations = try await request.perform(on: buffer.value)
        return FrameContent(lines: observations.compactMap { observation in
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
