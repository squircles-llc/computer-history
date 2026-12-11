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
        /// The sizes of the pictures asked about, in pixels.
        var sizes: [CGSize] { lock.withLock { asked.map { CGSize(width: $0.width, height: $0.height) } } }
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
        let reader = Reader()
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200)) { reader.read($0) }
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
        #expect(view.analyses.isEmpty)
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

    private func picture(gray: CGFloat, width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// A white picture of a display smaller than the screen is shown at its own size in the
    /// middle, on black. What floats near the screen's bottom edge is over the black; what
    /// floats over the picture is over white.
    @Test func theBrightnessBehindARectangleIsOfWhatIsDrawnThere() throws {
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 1600, height: 1000)) { _ in nil }
        view.show(picture(gray: 1, width: 800, height: 500), scale: 1)
        // The picture lies from 250 to 750 points up.
        let underThePicture = CGRect(x: 700, y: 40, width: 200, height: 30)
        #expect(view.brightness(behind: underThePicture) == 0)
        #expect(try #require(view.brightness(behind: CGRect(x: 700, y: 400, width: 200, height: 30))) > 0.95)
        // Half over the picture's bottom edge.
        #expect(abs(try #require(view.brightness(behind: CGRect(x: 700, y: 235, width: 200, height: 30))) - 0.5) < 0.02)

        // The same picture of a display at 2 pixels per point is 400 × 250 points.
        view.show(picture(gray: 1, width: 800, height: 500), scale: 2)
        #expect(view.brightness(behind: CGRect(x: 500, y: 300, width: 50, height: 30)) == 0)
        // One larger than the screen is fitted into it and covers its height.
        view.show(picture(gray: 1, width: 2000, height: 2000), scale: 1)
        #expect(try #require(view.brightness(behind: underThePicture)) > 0.95)
        #expect(view.brightness(behind: CGRect(x: 100, y: 40, width: 100, height: 30)) == 0)
        // With no picture the view is black.
        view.show(nil)
        #expect(view.brightness(behind: underThePicture) == 0)
    }

    /// While matches are called out the rest of the picture is dimmed, behind what floats
    /// over it too, and the view says when that starts and stops.
    @Test func thePictureIsDarkerBehindARectangleWhileHighlightsDimIt() throws {
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 500)) { _ in nil }
        view.show(picture(gray: 1, width: 800, height: 500), scale: 1)
        var changes = 0
        view.onDimmingChange = { changes += 1 }
        let rect = CGRect(x: 300, y: 40, width: 200, height: 30)
        view.highlights = [CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.05)]
        #expect(changes == 1)
        #expect(abs(try #require(view.brightness(behind: rect)) - 0.65) < 0.02)
        view.highlights = [CGRect(x: 0.2, y: 0.1, width: 0.2, height: 0.05)]
        #expect(changes == 1)
        view.highlights = []
        #expect(changes == 2)
        #expect(try #require(view.brightness(behind: rect)) > 0.95)
    }

    /// The text of a picture is read for selecting with the languages the user prefers, a
    /// language written in Chinese characters, kana or hangul first, as the frames' text is.
    @Test func textIsSelectedWithTheUsersLanguages() {
        #expect(FrameView.textConfiguration(preferredLanguages: ["en-US", "zh-Hans-US"]).locales == ["zh-Hans", "en-US"])
        #expect(FrameView.textConfiguration(preferredLanguages: ["ko-KR", "fr-CA"]).locales == ["ko-KR", "fr-FR"])
        #expect(FrameView.textConfiguration(preferredLanguages: ["en-GB"]).locales == ["en-US"])
        #expect(FrameView.textConfiguration(preferredLanguages: ["el-GR"]).locales.isEmpty)
    }

    /// A picture larger than the system reads well whole is read in the zones of the tiles
    /// the frames' text is read in, each once: a frame of a 5K display in six parts.
    @Test(.timeLimit(.minutes(1))) func aLargePictureIsReadInParts() async throws {
        let reader = Reader()
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900)) { reader.read($0) }
        view.resumeAnalysis()
        view.show(TestImages.screenImage(width: 5120, height: 2880), scale: 2)
        try await waitUntilRead(view)
        let zones = RecognitionTiles(pixelWidth: 5120, pixelHeight: 2880).tiles.map(\.zone)
        #expect(reader.sizes.count == 6)
        #expect(reader.sizes == zones.map { CGRect(x: $0.minX * 5120, y: $0.minY * 2880, width: $0.width * 5120, height: $0.height * 2880).integral.size })
    }
}
