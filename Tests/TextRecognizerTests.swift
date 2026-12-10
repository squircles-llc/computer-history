import Foundation
import Testing
@testable import App

/// Vision's reading of captured frames. The other tests of text use `TestReader`.
@Suite struct TextRecognizerTests {
    /// Vision gets ready on its sample line and reads the lines of a frame in order, where
    /// they were drawn. While other work keeps the Neural Engine busy, Vision's models fail
    /// at times; the app then leaves the frame unfinished and reads it again later, and the
    /// test does the same, every 5 s for up to a minute, saying why each try failed.
    @Test(.timeLimit(.minutes(2))) func visionReadsTheLinesOfAFrame() async throws {
        let lines = ["Quarterly budget review", "Flight confirmation ZX81"]
        let buffer = TestImages.pixelBuffer(lines: lines)
        let drawn = try #require(TestImages.lines(of: buffer))
        let recognizer = TextRecognizer()
        var failures: [String] = []
        for _ in 0..<12 {
            do {
                try await recognizer.prepare()
                let read = try await recognizer.recognize(buffer).lines
                #expect(read.map(\.text) == lines)
                for (line, place) in zip(read, drawn) {
                    #expect(line.box.intersects(place.box), "\(line.text): read at \(line.box), drawn at \(place.box)")
                }
                return
            } catch {
                failures.append(error.localizedDescription)
                try await Task.sleep(for: .seconds(5))
            }
        }
        Issue.record("Vision did not read the frame: \(failures)")
    }
}
