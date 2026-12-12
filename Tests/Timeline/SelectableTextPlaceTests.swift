import AppKit
import Testing
import VisionKit
@testable import App

/// The highlights of the selectable text and its selection lie on the text in the picture,
/// within a point, for a picture read in parts and for one read whole, at different sizes of
/// the view. The text is read by the system's analyzer, as in the app: where the overlay puts
/// what it read is what is tested. The view is drawn off screen and measured in its pixels.
@MainActor struct SelectableTextPlaceTests {
    struct Layout: CustomTestStringConvertible, Sendable {
        let view: CGSize
        let pixels: CGSize
        let scale: Double
        var testDescription: String { "\(Int(pixels.width))×\(Int(pixels.height)) at \(Int(scale))× in \(Int(view.width))×\(Int(view.height))" }
    }

    /// A word drawn on the page and the box of its ink, in points of the view, origin at the bottom left.
    private struct Word {
        let text: String
        let ink: CGRect
    }

    /// The largest distance between a mark's centre and the centre of its word's ink, in points.
    private static let tolerance = 1.0

    @Test(.timeLimit(.minutes(2)), arguments: [
        // A 4K display's frame, read in six parts, filling the view and letterboxed in it.
        Layout(view: CGSize(width: 1600, height: 900), pixels: CGSize(width: 4096, height: 2304), scale: 2),
        Layout(view: CGSize(width: 1200, height: 1000), pixels: CGSize(width: 4096, height: 2304), scale: 2),
        // A smaller display's frame, read whole, shown at its own size in the middle.
        Layout(view: CGSize(width: 1600, height: 900), pixels: CGSize(width: 2000, height: 1200), scale: 2),
    ])
    func theHighlightsAndTheSelectionLieOnTheText(layout: Layout) async throws {
        let view = FrameView(frame: NSRect(origin: .zero, size: layout.view), clock: ContinuousClock(), readText: FrameView.systemReader())
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = view
        defer { window.contentView = NSView() }
        let width = Int(layout.pixels.width), height = Int(layout.pixels.height)
        let zones = RecognitionTiles(pixelWidth: width, pixelHeight: height).tiles.map(\.zone)
        let (page, placed) = Self.page(width: width, height: height, zones: zones)
        view.resumeAnalysis()
        // The system's analysis service fails at times while other work keeps the Neural
        // Engine busy; the picture is shown again, as a new picture, until every part was read.
        for _ in 0..<5 where view.analyses.count < zones.count {
            view.show(page.copy(), scale: layout.scale)
            await view.settled()
        }
        try #require(view.analyses.count == zones.count, "Read \(view.analyses.count) of \(zones.count) parts")
        view.layoutSubtreeIfNeeded()
        let picture = Self.pictureRect(pixels: layout.pixels, scale: layout.scale, in: view.bounds)
        // Each word's ink, from the page's pixels to the view's points.
        let words = placed.map { text, ink in
            Word(text: text, ink: CGRect(
                x: picture.minX + ink.minX / layout.pixels.width * picture.width,
                y: picture.maxY - ink.maxY / layout.pixels.height * picture.height,
                width: ink.width / layout.pixels.width * picture.width,
                height: ink.height / layout.pixels.height * picture.height
            ))
        }

        // Highlighted, the picture is veiled but for an opening around each word.
        view.isSelectableTextHighlighted = true
        // The system draws the highlight when it has laid it out; the test's time limit ends a
        // wait for one it never draws.
        var openings: [CGRect] = []
        while true {
            openings = Self.regions(of: Self.render(view), in: picture) { $0.r >= 245 && $0.g >= 245 && $0.b >= 245 }
            if Self.covers(openings, words) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Self.write(Self.render(view), name: "selectable-text-highlighted-\(width)-\(Int(layout.view.width))")
        Self.expectMarks(openings, on: words, kind: "highlight")
        view.isSelectableTextHighlighted = false

        // Selected, each part's text has a band over it. A selection stays within its part, so
        // each part's text is selected in turn, as ⌘A selects it.
        for overlay in view.subviews.compactMap({ $0 as? ImageAnalysisOverlayView }) {
            let selection = try #require(Self.descendants(of: overlay).first { $0.responds(to: #selector(NSResponder.selectAll(_:))) })
            window.makeFirstResponder(selection)
            selection.selectAll(nil)
            #expect(overlay.hasActiveTextSelection)
            var bands: [CGRect] = []
            while true {
                bands = Self.regions(of: Self.render(view), in: picture) { Int($0.b) > Int($0.r) + 25 }
                if Self.covers(bands, words.filter { overlay.selectedText.contains($0.text) }) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let selected = overlay.selectedText
            let partWords = words.filter { selected.contains($0.text) }
            #expect(!partWords.isEmpty, "Nothing selected in \(overlay.frame)")
            Self.expectMarks(bands, on: partWords, kind: "selection")
        }
        try Self.write(Self.render(view), name: "selectable-text-selected-\(width)-\(Int(layout.view.width))")
    }

    /// Whether every word has a mark over the middle of its ink.
    private static func covers(_ marks: [CGRect], _ words: [Word]) -> Bool {
        words.allSatisfy { word in marks.contains { $0.contains(CGPoint(x: word.ink.midX, y: word.ink.midY)) } }
    }

    /// Expects one mark over each word, centred on its ink within the tolerance.
    private static func expectMarks(_ marks: [CGRect], on words: [Word], kind: String) {
        for word in words {
            let center = CGPoint(x: word.ink.midX, y: word.ink.midY)
            guard let mark = marks.first(where: { $0.contains(center) }) else {
                Issue.record("No \(kind) over \(word.text) at \(word.ink); marks: \(marks)")
                continue
            }
            #expect(abs(mark.midX - word.ink.midX) <= tolerance && abs(mark.midY - word.ink.midY) <= tolerance, "\(kind) of \(word.text) at \(mark), ink at \(word.ink)")
        }
    }

    /// Where the picture lies in the view, as `FrameView` places it.
    private static func pictureRect(pixels: CGSize, scale: Double, in bounds: CGRect) -> CGRect {
        let size = FrameView.fittedSize(pixelWidth: Int(pixels.width), pixelHeight: Int(pixels.height), scale: scale, in: bounds.size)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// A white page with a word of capitals in each zone, and the box of each word's ink in
    /// pixels, origin at the top left. Each word lies off its zone's middle in its own way, so
    /// that no word lies where another one's mark would be if a zone were shifted or mirrored.
    private static func page(width: Int, height: Int, zones: [CGRect]) -> (CGImage, [(text: String, ink: CGRect)]) {
        let texts = ["HARBOR", "LANTERN", "MEADOW", "QUARTZ", "TIMBER", "VELVET"]
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 64), .foregroundColor: NSColor.black]
        var origins: [(String, CGPoint)] = []
        let image = TestImages.screenImage(width: width, height: height) { context in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            let places: [(x: CGFloat, y: CGFloat)] = [(0.3, 0.3), (0.6, 0.65), (0.4, 0.45), (0.7, 0.6), (0.35, 0.75), (0.55, 0.35)]
            for ((zone, text), place) in zip(zip(zones, texts), places) {
                let string = NSAttributedString(string: text, attributes: attributes)
                let size = string.size()
                // The place in the zone, in the context's coordinates (origin at the bottom left).
                let middle = CGPoint(x: zone.minX + place.x * zone.width, y: zone.minY + place.y * zone.height)
                let origin = CGPoint(x: middle.x * CGFloat(width) - size.width / 2, y: (1 - middle.y) * CGFloat(height) - size.height / 2)
                string.draw(at: origin)
                origins.append((text, CGPoint(x: origin.x, y: CGFloat(height) - origin.y - size.height)))
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        let bitmap = Bitmap(image)
        let words = origins.map { text, topLeft in
            let size = NSAttributedString(string: text, attributes: attributes).size()
            return (text, bitmap.box(in: CGRect(origin: topLeft, size: size).insetBy(dx: -4, dy: -4)) { $0.r < 128 })
        }
        return (image, words)
    }

    private static func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    /// Pixels a point in the pictures of the view, as on a Retina display.
    private static let renderScale = 2

    /// The view's layers drawn at `renderScale` pixels a point.
    private static func render(_ view: NSView) -> Bitmap {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let context = CGContext(
            data: nil, width: Int(view.bounds.width) * renderScale, height: Int(view.bounds.height) * renderScale, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.scaleBy(x: CGFloat(renderScale), y: CGFloat(renderScale))
        view.layer!.render(in: context)
        return Bitmap(context.makeImage()!)
    }

    /// The boxes, in points of the view (origin at the bottom left), of the connected regions
    /// of pixels of a render that pass `test` inside `rect`, leaving out specks.
    private static func regions(of bitmap: Bitmap, in rect: CGRect, where test: (Bitmap.Pixel) -> Bool) -> [CGRect] {
        let scale = CGFloat(renderScale)
        let minX = max(0, Int((rect.minX * scale).rounded(.up))), maxX = min(bitmap.width, Int((rect.maxX * scale).rounded(.down)))
        let minRow = max(0, bitmap.height - Int((rect.maxY * scale).rounded(.down))), maxRow = min(bitmap.height, bitmap.height - Int((rect.minY * scale).rounded(.up)))
        var seen = [Bool](repeating: false, count: bitmap.width * bitmap.height)
        var boxes: [CGRect] = []
        for row in minRow..<maxRow {
            for x in minX..<maxX where !seen[row * bitmap.width + x] && test(bitmap[x, row]) {
                var stack = [(x, row)], count = 0
                var low = (x, row), high = (x, row)
                seen[row * bitmap.width + x] = true
                while let (px, py) = stack.popLast() {
                    count += 1
                    low = (min(low.0, px), min(low.1, py)); high = (max(high.0, px), max(high.1, py))
                    for (nx, ny) in [(px - 1, py), (px + 1, py), (px, py - 1), (px, py + 1)]
                    where nx >= minX && nx < maxX && ny >= minRow && ny < maxRow && !seen[ny * bitmap.width + nx] && test(bitmap[nx, ny]) {
                        seen[ny * bitmap.width + nx] = true
                        stack.append((nx, ny))
                    }
                }
                guard count >= 800, high.0 - low.0 < (maxX - minX) / 2 else { continue }
                boxes.append(CGRect(
                    x: CGFloat(low.0) / scale, y: CGFloat(bitmap.height - high.1 - 1) / scale,
                    width: CGFloat(high.0 - low.0 + 1) / scale, height: CGFloat(high.1 - low.1 + 1) / scale
                ))
            }
        }
        return boxes
    }

    private static func write(_ bitmap: Bitmap, name: String) throws {
        guard let directory = PreviewImage.directory else { return }
        try NSBitmapImageRep(cgImage: bitmap.image).representation(using: .png, properties: [:])?.write(to: directory.appending(path: "\(name).png"))
    }

    /// The pixels of an image as 8-bit RGBA, rows from the top.
    private struct Bitmap {
        struct Pixel { let r, g, b: UInt8 }
        let image: CGImage
        let width: Int
        let height: Int
        private let bytes: [UInt8]

        init(_ image: CGImage) {
            self.image = image
            width = image.width
            height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let context = CGContext(
                data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            self.bytes = bytes
        }

        subscript(x: Int, row: Int) -> Pixel {
            let index = (row * width + x) * 4
            return Pixel(r: bytes[index], g: bytes[index + 1], b: bytes[index + 2])
        }

        /// The box, in pixels with the origin at the top left, of the pixels in `rect` that pass `test`.
        func box(in rect: CGRect, where test: (Pixel) -> Bool) -> CGRect {
            var low = (Int.max, Int.max), high = (-1, -1)
            for row in max(0, Int(rect.minY))..<min(height, Int(rect.maxY)) {
                for x in max(0, Int(rect.minX))..<min(width, Int(rect.maxX)) where test(self[x, row]) {
                    low = (min(low.0, x), min(low.1, row)); high = (max(high.0, x), max(high.1, row))
                }
            }
            return high.0 < 0 ? .null : CGRect(x: low.0, y: low.1, width: high.0 - low.0 + 1, height: high.1 - low.1 + 1)
        }
    }
}
