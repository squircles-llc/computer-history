import AppKit
import Testing
import VisionKit
@testable import App

/// The text of the picture shown is read only while the overlay is open, and once for each
/// picture. The reading is the test's own, which counts what it is asked: the system's
/// analysis service is not part of what is tested.
@MainActor struct FrameViewTests {
    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [CGImage] = []
        var count: Int { lock.withLock { asked.count } }
        func read(_ image: CGImage) -> ImageAnalysis? {
            lock.withLock { asked.append(image) }
            return nil
        }
    }

    private func picture(_ text: String) -> CGImage {
        let image = NSImage(size: NSSize(width: 800, height: 200), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            (text as NSString).draw(at: NSPoint(x: 20, y: 80), withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
            return true
        }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }

    private func waitUntilRead(_ view: FrameView) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !view.isTextRead, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test(.timeLimit(.minutes(1))) func textIsReadOnlyWhileTheOverlayIsOpen() async throws {
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
        let reader = Reader()
        view.readText = { reader.read($0) }
        // Shown while closed: not read.
        view.show(picture("Closed"))
        try await Task.sleep(for: .milliseconds(600))
        #expect(!view.isTextRead)
        #expect(reader.count == 0)

        // Opened: the picture shown is read once it has settled; a reading that found
        // nothing leaves the overlay without an analysis.
        view.resumeAnalysis()
        try await waitUntilRead(view)
        #expect(view.isTextRead)
        #expect(reader.count == 1)
        #expect(view.analysis == nil)
        // Closed and opened again: the same picture is not read again.
        view.stopAnalysis()
        view.resumeAnalysis()
        try await Task.sleep(for: .milliseconds(600))
        #expect(reader.count == 1)

        // A picture shown and closed before it settled is not read.
        view.show(picture("Gone"))
        view.stopAnalysis()
        try await Task.sleep(for: .milliseconds(600))
        #expect(!view.isTextRead)
        #expect(reader.count == 1)
    }
}
