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

    @Test(.timeLimit(.minutes(1))) func textIsReadOnlyWhileTheOverlayIsOpen() async throws {
        let reader = Reader()
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200), clock: ContinuousClock()) { reader.read($0) }
        // Shown while closed: not read.
        view.show(picture("Closed"))
        await view.settled()
        #expect(!view.isTextRead)
        #expect(reader.count == 0)

        // Opened: the picture shown is read once it has settled; a reading that found
        // nothing leaves the overlay without an analysis.
        view.resumeAnalysis()
        await view.settled()
        #expect(view.isTextRead)
        #expect(reader.count == 1)
        #expect(view.analyses.isEmpty)
        // Closed and opened again: the same picture is not read again.
        view.stopAnalysis()
        view.resumeAnalysis()
        await view.settled()
        #expect(reader.count == 1)

        // A picture shown and closed before it settled is not read.
        view.show(picture("Gone"))
        view.stopAnalysis()
        await view.settled()
        #expect(!view.isTextRead)
        #expect(reader.count == 1)
    }

    /// VisionKit needs a reading with text to lay out a highlight. The choice is kept
    /// while a picture is being read, even when its reading finds no text.
    @Test(.timeLimit(.minutes(1))) func anEmptyTextLayerIsNeverAskedToHighlight() async throws {
        let clock = TestClock()
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200), clock: clock) { _ in nil }
        view.show(picture("Waiting"))
        view.resumeAnalysis()
        let layer = try #require(view.subviews.compactMap { $0 as? ImageAnalysisOverlayView }.first)
        view.isSelectableTextHighlighted = true
        #expect(view.isTextPending && !layer.selectableItemsHighlighted)
        await clock.advance(by: FrameView.readingDelay)
        await view.settled()
        #expect(view.isSelectableTextHighlighted && view.readingResult == .noText)
        view.isSelectableTextHighlighted = false
        view.isSelectableTextHighlighted = true
        #expect(!layer.selectableItemsHighlighted)
    }

    /// The text of the picture shown is on its way from the moment the picture is shown, or
    /// the overlay opens on it, until its reading ends, also with nothing found; another
    /// picture shown in that time keeps it so without a word.
    @Test(.timeLimit(.minutes(1))) func textIsPendingUntilTheReadingOfThePictureShownEnds() async throws {
        let reader = Reader()
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200), clock: ContinuousClock()) { reader.read($0) }
        var changes: [Bool] = []
        view.onTextPendingChange = { [unowned view] in changes.append(view.isTextPending) }
        // Nothing shown, and shown while closed: nothing is on its way.
        view.resumeAnalysis()
        #expect(!view.isTextPending)
        view.stopAnalysis()
        view.show(picture("Closed"))
        #expect(!view.isTextPending)
        #expect(changes.isEmpty)

        view.resumeAnalysis()
        #expect(view.isTextPending)
        // Another picture before the first is read: still on its way.
        view.show(picture("Next"))
        #expect(view.isTextPending)
        #expect(changes == [true])
        await view.settled()
        #expect(!view.isTextPending)
        #expect(reader.count == 1)
        #expect(changes == [true, false])

        // The next picture starts it again; closing the overlay ends it; no picture ends it.
        view.show(picture("Third"))
        #expect(view.isTextPending)
        view.stopAnalysis()
        #expect(!view.isTextPending)
        view.resumeAnalysis()
        #expect(view.isTextPending)
        view.show(nil)
        #expect(!view.isTextPending)
        #expect(changes == [true, false, true, false, true, false])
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

    @Test func switchingTheaterModeStartsAtTheVisiblePicture() throws {
        let full = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let inset = CGRect(x: 184, y: 180, width: 1072, height: 670)
        for anchor in [CGPoint.zero, CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0, y: 1)] {
            for (from, to) in [(full, inset), (inset, full)] {
                let view = NSView(frame: full)
                view.wantsLayer = true
                let layer = try #require(view.layer)
                layer.anchorPoint = anchor
                Theater.transition(on: view, from: from, to: to)
                let animation = try #require(layer.animation(forKey: "theater") as? CABasicAnimation)
                let transform = try #require((animation.fromValue as? NSValue)?.caTransform3DValue)
                let x = anchor.x * full.width, y = anchor.y * full.height
                for (before, after) in [(from.minX, to.minX), (from.maxX, to.maxX)] {
                    #expect(abs((after - x) * transform.m11 + x + transform.m41 - before) < 0.001)
                }
                for (before, after) in [(from.minY, to.minY), (from.maxY, to.maxY)] {
                    #expect(abs((after - y) * transform.m22 + y + transform.m42 - before) < 0.001)
                }
            }
        }
    }

    @Test func thePictureAndLightEaseTogetherInBothDirections() throws {
        for enabled in [true, false] {
            let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), clock: ContinuousClock()) { _ in nil }
            view.show(picture(gray: 1, width: 800, height: 500), scale: 1)
            let layer = try #require(view.layer)
            view.configureTheater(enabled: !enabled, controlsInset: 102, animated: false)
            view.layoutSubtreeIfNeeded()
            view.configureTheater(enabled: enabled, controlsInset: 102, animated: true)
            view.layoutSubtreeIfNeeded()
            let picture = try #require(layer.animation(forKey: "theater"))
            let light = try #require(layer.sublayers?.first?.animation(forKey: "light"))
            for animation in [picture, light] {
                #expect(animation.duration == 0.75)
                let curve = try #require(animation.timingFunction)
                var point: [Float] = [0, 0]
                curve.getControlPoint(at: 1, values: &point)
                #expect(point == [0.4, 0])
                curve.getControlPoint(at: 2, values: &point)
                #expect(point == [0.6, 1])
            }
        }
    }

    @Test func reversingASwitchReusesTheLightAndACutStopsBothAnimations() throws {
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), clock: ContinuousClock()) { _ in nil }
        let layer = try #require(view.layer)
        view.show(picture(gray: 1, width: 800, height: 500), scale: 1)
        let initial = layer.sublayers?.count ?? 0
        view.configureTheater(enabled: true, controlsInset: 102, animated: true)
        view.layoutSubtreeIfNeeded()
        let light = try #require(layer.sublayers?.first)
        #expect(layer.animation(forKey: "theater") != nil)
        view.configureTheater(enabled: false, controlsInset: 102, animated: true)
        #expect(layer.sublayers?.first === light)
        #expect(light.opacity == 0)
        view.configureTheater(enabled: true, controlsInset: 102, animated: true)
        #expect(layer.sublayers?.first === light)
        #expect(light.opacity == 1)
        #expect(layer.sublayers?.count == initial + 1)
        view.configureTheater(enabled: false, controlsInset: 102, animated: false)
        #expect(layer.animation(forKey: "theater") == nil)
        #expect(layer.sublayers?.count == initial)
        #expect(light.superlayer == nil)
    }

    /// The reflected Dock is light on the floor. Only the actual Dock can be selected.
    @Test func theReflectionFollowsThePictureWithoutStartingAnotherReading() async throws {
        let reader = Reader()
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), clock: ContinuousClock()) { reader.read($0) }
        let white = picture(gray: 1, width: 800, height: 500)
        view.show(white, scale: 1)
        view.resumeAnalysis()
        await view.settled()
        let readings = reader.count
        let layer = try #require(view.layer)
        let count = layer.sublayers?.count ?? 0
        view.configureTheater(enabled: true, controlsInset: 102, animated: false)
        view.layoutSubtreeIfNeeded()
        let light = try #require(layer.sublayers?.first)
        let screen = try #require(layer.sublayers?.first { $0.contents != nil })
        #expect(screen.frame.minY > 102)
        #expect(abs(screen.frame.width / screen.frame.height - 1.6) < 0.001)
        #expect(layer.animation(forKey: "theater") == nil)
        let reflection = try #require(light.sublayers?.first { $0.transform.m22 == -1 && $0.transform.m24 == 0 })
        let strip = try #require(reflection.sublayers?.first)
        #expect((strip.contents as AnyObject?) === white)
        #expect((screen.contents as AnyObject?) === white)
        // The subdued reflection and the wide pool of light are independent.
        #expect(reflection.opacity > 0.15 && reflection.opacity < 0.22)
        let blur = try #require(reflection.filters?.first as? CIFilter)
        let radius = try #require(blur.value(forKey: kCIInputRadiusKey) as? NSNumber)
        #expect(radius.floatValue == 18)
        #expect(light.sublayers?.allSatisfy { $0.compositingFilter == nil } == true)
        #expect(reflection.contentsFormat == .RGBA16Float)
        let projected = light.convert(strip.bounds, from: strip)
        #expect(projected.width == screen.frame.width)
        #expect(projected.midX == screen.frame.midX)
        let mask = try #require(reflection.mask as? CAGradientLayer)
        let colors = try #require(mask.colors as? [CGColor])
        let stops = try #require(mask.locations)
        #expect(mask.startPoint.y == 0 && mask.endPoint.y == 1)
        try #require(stops.count == colors.count)
        #expect(stops.first == 0)
        #expect(colors.first?.alpha == 1 && colors.last?.alpha == 0)
        for index in colors.indices.dropFirst() {
            #expect(stops[index - 1].doubleValue < stops[index].doubleValue)
            #expect(colors[index - 1].alpha > colors[index].alpha)
        }
        #expect(mask.frame == reflection.bounds)
        let margin = CGFloat(radius.doubleValue) * 3
        #expect(strip.frame.minX - mask.frame.minX >= margin)
        #expect(mask.frame.maxX - strip.frame.maxX >= margin)
        #expect(reflection.frame.midX == screen.frame.midX)
        let gap = screen.frame.minY - reflection.frame.maxY
        #expect(abs(gap - min(12, screen.frame.height * 0.015)) < 0.001)
        #expect(strip.contentsRect.minY == 0)
        #expect(strip.contentsRect.height < 1)
        #expect(view.hitTest(NSPoint(x: 400, y: 95)) === view)
        #expect(reader.count == readings)
        let black = picture(gray: 0, width: 800, height: 500)
        view.show(black, scale: 1)
        #expect((strip.contents as AnyObject?) === black)
        view.show(nil)
        #expect(light.isHidden)
        #expect(strip.contents == nil)
        view.configureTheater(enabled: false, controlsInset: 102, animated: false)
        view.show(white, scale: 1)
        view.layoutSubtreeIfNeeded()
        #expect(layer.sublayers?.count == count)
        #expect(screen.frame == view.bounds)
        view.stopAnalysis()
    }

    /// A white picture of a display smaller than the screen is shown at its own size in the
    /// middle, on black. What floats near the screen's bottom edge is over the black; what
    /// floats over the picture is over white.
    @Test func theBrightnessBehindARectangleIsOfWhatIsDrawnThere() throws {
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 1600, height: 1000), clock: ContinuousClock()) { _ in nil }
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
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), clock: ContinuousClock()) { _ in nil }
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

    /// The text of a picture is read for selecting with the languages the frames' text is
    /// read with, the same for every user.
    @Test func textIsSelectedWithTheReadersLanguages() {
        #expect(FrameView.textConfiguration(languages: TextRecognizer.firstLanguages).locales == ["zh-Hans", "en-US"])
        #expect(FrameView.textConfiguration(languages: TextRecognizer.secondLanguages).locales == ["en-US"])
    }

    /// A picture larger than the system reads well whole is read in the zones of the tiles
    /// the frames' text is read in, each once: a frame of a 5K display in six parts.
    @Test(.timeLimit(.minutes(1))) func aLargePictureIsReadInParts() async throws {
        let reader = Reader()
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900), clock: ContinuousClock()) { reader.read($0) }
        view.resumeAnalysis()
        view.show(TestImages.screenImage(width: 5120, height: 2880), scale: 2)
        await view.settled()
        #expect(view.isTextRead)
        let zones = RecognitionTiles(pixelWidth: 5120, pixelHeight: 2880).tiles.map(\.zone)
        #expect(reader.sizes.count == 6)
        #expect(reader.sizes == zones.map { CGRect(x: $0.minX * 5120, y: $0.minY * 2880, width: $0.width * 5120, height: $0.height * 2880).integral.size })
    }

    /// What reading the picture's text came to is kept for the picture shown, and VoiceOver
    /// reads it as the picture's value: nothing found, failed, or failed in part. A failure
    /// is not taken for a picture without text.
    @Test(.timeLimit(.minutes(1))) func theReadingsResultIsKeptAndSaid() async throws {
        struct Unreadable: Error {}
        let failing = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200), clock: ContinuousClock()) { _ in throw Unreadable() }
        failing.resumeAnalysis()
        failing.show(picture("Failed"))
        #expect(failing.readingResult == nil && failing.accessibilityValue() == nil)
        await failing.settled()
        #expect(failing.readingResult == .failed)
        #expect(failing.accessibilityValue() as? String == "Couldn’t Read Text")
        #expect(failing.accessibilityRole() == .image && failing.accessibilityLabel() == "Picture of the screen")
        // Another picture has no result until its own reading ends.
        failing.show(picture("Next"))
        #expect(failing.readingResult == nil && failing.accessibilityValue() == nil)

        let empty = FrameView(frame: NSRect(x: 0, y: 0, width: 800, height: 200), clock: ContinuousClock()) { _ in nil }
        empty.resumeAnalysis()
        empty.show(picture("Nothing"))
        await empty.settled()
        #expect(empty.readingResult == .noText)
        #expect(empty.accessibilityValue() as? String == "No Text Found")

        // Of a picture read in parts, one part fails.
        var asked = 0
        let partly = FrameView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900), clock: ContinuousClock()) { _ in
            asked += 1
            if asked == 2 { throw Unreadable() }
            return nil
        }
        partly.resumeAnalysis()
        partly.show(TestImages.screenImage(width: 5120, height: 2880), scale: 2)
        await partly.settled()
        #expect(asked == 6)
        #expect(partly.readingResult == .partlyFailed)
        #expect(partly.accessibilityValue() as? String == "Couldn’t Read Some Text")
    }
}
