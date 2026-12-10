import AppKit
import Testing
import VisionKit
@testable import App

/// The text of the picture shown is read only while the overlay is open, once for each
/// picture, and the overlay is given only an analysis that found text.
@MainActor struct FrameViewTests {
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

    @Test func textIsReadOnlyWhileTheOverlayIsOpen() async throws {
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
        // Shown while closed: not read.
        view.show(picture("Closed"))
        try await Task.sleep(for: .milliseconds(600))
        #expect(!view.isTextRead)

        // Opened: the picture shown is read once it has settled.
        view.resumeAnalysis()
        try await waitUntilRead(view)
        #expect(view.isTextRead)
        // Whatever the system found, the overlay holds an analysis only when it has text.
        #expect(view.analysis.map { $0.hasResults(for: .text) } ?? true)

        // A picture shown and closed before it settled is not read.
        view.show(picture("Gone"))
        view.stopAnalysis()
        try await Task.sleep(for: .milliseconds(600))
        #expect(!view.isTextRead)
    }
}
