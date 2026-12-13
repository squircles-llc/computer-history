import CoreGraphics
import CoreVideo
@testable import App

/// Reads text without Vision, for tests of what is done with text: the lines `TestImages`
/// drew on a captured frame, and lines given here for a frame decoded from its chunk, which
/// carries no record of them. Vision's own reading is tested in `TextRecognizerTests`; its
/// models fail at times while other work keeps the Neural Engine busy.
nonisolated struct TestReader: TextReader {
    /// What a frame decoded from its chunk says.
    var linesOfStoredFrames: [String] = []
    /// How long a reading takes, as one request with the reader's time limit; a reading is
    /// cancelled when it is given up on.
    var duration: Duration = .zero
    /// Told when a reading begins.
    var started: AsyncStream<Void>.Continuation?
    /// Which reader it stands for: frames read under another name are read again.
    var provenance = "test-reader"

    func prepare() async throws {}

    func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) async throws -> FrameText {
        FrameText(content: try await lines(of: pixelBuffer, limit: limit), record: nil)
    }

    private func lines(of pixelBuffer: CVReadOnlyPixelBuffer, limit: TimeLimit.Bound) async throws -> FrameContent {
        started?.yield()
        let duration = duration
        try await limit.run { try await Task.sleep(for: duration) }
        // A frame decoded from its chunk carries no record of the lines drawn on it.
        guard let drawn = TestImages.lines(of: pixelBuffer) else {
            return FrameContent(lines: linesOfStoredFrames.enumerated().map { index, text in
                FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1 + Double(index) * 0.1, width: 0.5, height: 0.04))
            })
        }
        return FrameContent(lines: drawn)
    }
}
