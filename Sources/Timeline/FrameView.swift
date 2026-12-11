import AppKit
import VisionKit

/// Shows a recorded frame, lets its text be selected, and highlights search matches.
final class FrameView: NSView, ImageAnalysisOverlayViewDelegate {
    private let imageLayer = CALayer()
    private let dimmingLayer = CAShapeLayer()
    private let outlineLayer = CAShapeLayer()
    private let textOverlay = ImageAnalysisOverlayView()
    /// Reads the text of a picture for selecting; `nil` when it could not. The system's
    /// analyzer, asked only for text, unless a test gives another.
    var readText: @MainActor (CGImage) async -> ImageAnalysis? = { [analyzer = ImageAnalyzer()] image in
        try? await analyzer.analyze(image, orientation: .up, configuration: .init(.text))
    }
    private var analysisTask: Task<Void, Never>?
    /// The image whose analysis was finished, whether or not it found text.
    private var analyzedImage: CGImage?
    /// Whether the text of the image shown is read: only while someone can look at it.
    private var readsText = false

    private(set) var image: CGImage?
    /// Pixels per point of the display the image was recorded on, where that is known.
    private var scale: Double?
    /// Unit rectangles (top-left origin) of the text to call out, typically search matches.
    var highlights: [CGRect] = [] {
        didSet {
            updateHighlights()
            if highlights.isEmpty != oldValue.isEmpty { onDimmingChange?() }
        }
    }
    /// Called when the view starts or stops dimming the picture around `highlights`, which
    /// changes `brightness(behind:)` everywhere.
    var onDimmingChange: (() -> Void)?
    /// How dark the veil over everything but the highlights is.
    private static let dimmingOpacity = 0.35
    /// Whether all the selectable text in the frame is highlighted, to show what can be
    /// selected. It stays on from frame to frame until turned off.
    var isSelectableTextHighlighted = false {
        didSet { textOverlay.selectableItemsHighlighted = isSelectableTextHighlighted }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        dimmingLayer.fillRule = .evenOdd
        dimmingLayer.fillColor = NSColor(white: 0, alpha: Self.dimmingOpacity).cgColor
        outlineLayer.fillColor = nil
        outlineLayer.strokeColor = NSColor(srgbRed: 1, green: 0.84, blue: 0.3, alpha: 1).cgColor
        outlineLayer.lineWidth = 2
        for sublayer in [imageLayer, dimmingLayer, outlineLayer] { layer?.addSublayer(sublayer) }
        textOverlay.preferredInteractionTypes = .textSelection
        // No Live Text button in the corner, where it would sit under the timeline controls.
        // The overlay has its own button for what it does (`isSelectableTextHighlighted`).
        textOverlay.isSupplementaryInterfaceHidden = true
        // The text layer covers the whole view and is told where the picture lies in it
        // (`contentsRect(for:)`), as it is for an image view that fits its image. Resized
        // to each picture instead, it shrinks past the parts VisionKit places inside it
        // and their constraints conflict.
        textOverlay.frame = bounds
        textOverlay.autoresizingMask = [.width, .height]
        textOverlay.delegate = self
        addSubview(textOverlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows an image. Text selection becomes available shortly after the image settles,
    /// so that scrubbing does not analyze every frame passing by.
    func show(_ image: CGImage?, scale: Double? = nil) {
        self.image = image
        self.scale = scale
        imageLayer.contents = image
        textOverlay.analysis = nil
        analyzedImage = nil
        needsLayout = true
        if readsText { analyzeShownImage() }
    }

    /// Stops reading the text of the images shown, while nobody can look at them.
    func stopAnalysis() {
        readsText = false
        analysisTask?.cancel()
        analysisTask = nil
    }

    /// Reads the text of the images shown, each once it has settled; the one shown now
    /// unless that was done.
    func resumeAnalysis() {
        readsText = true
        analyzeShownImage()
    }

    /// The image's text, read once, for the overlay; `nil` until it is read or when it holds none.
    var analysis: ImageAnalysis? { textOverlay.analysis }
    /// Whether the text of the image shown was read, whether or not it held any.
    var isTextRead: Bool { image != nil && analyzedImage === image }

    private func analyzeShownImage() {
        analysisTask?.cancel()
        guard let image, analyzedImage !== image else { return }
        analysisTask = Task { [readText, weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            let analysis = await readText(image)
            guard !Task.isCancelled, let self, self.image === image else { return }
            // Read once, whether or not it worked: a picture the system could not read is not
            // asked about again while it is shown.
            analyzedImage = image
            // The overlay is given only an analysis with text in it: one without has nothing
            // to select, and the overlay's own checks of it (whether it can be translated,
            // what it holds) fail on it and say so in the log.
            guard let analysis, analysis.hasResults(for: .text) else { return }
            textOverlay.analysis = analysis
            // A new analysis starts without the highlight; put it back if it is switched on.
            textOverlay.selectableItemsHighlighted = isSelectableTextHighlighted
        }
    }

    /// The part of the view covered by the image.
    private var imageRect: CGRect {
        guard let image else { return bounds }
        let size = Self.fittedSize(
            pixelWidth: image.width, pixelHeight: image.height,
            scale: scale ?? Double(window?.backingScaleFactor ?? 1), in: bounds.size
        )
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The average brightness, from 0 to 1, of what the view draws behind a rectangle of
    /// it: the picture where the picture lies, the view's black around it, and over both
    /// the veil that dims everything but the highlights. The openings in the veil are
    /// small beside anything that floats over the view and are counted as veiled.
    func brightness(behind rect: CGRect) -> Double? {
        guard let brightness = BackdropTone.brightness(behind: rect, of: image, drawnIn: imageRect, onGround: 0) else { return nil }
        return highlights.isEmpty ? brightness : brightness * (1 - Self.dimmingOpacity)
    }

    /// The size at which an image is shown: the size it had on its display, in points,
    /// made smaller in proportion where that does not fit. It is never enlarged.
    nonisolated static func fittedSize(pixelWidth: Int, pixelHeight: Int, scale: Double, in available: CGSize) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0, scale > 0 else { return available }
        let natural = CGSize(width: CGFloat(pixelWidth) / scale, height: CGFloat(pixelHeight) / scale)
        let factor = min(1, available.width / natural.width, available.height / natural.height)
        return CGSize(width: natural.width * factor, height: natural.height * factor)
    }

    override func layout() {
        super.layout()
        imageLayer.frame = imageRect
        dimmingLayer.frame = bounds
        outlineLayer.frame = bounds
        textOverlay.setContentsRectNeedsUpdate()
        updateHighlights()
    }

    /// Where the picture lies in the view, in unit coordinates. The picture is centred, so
    /// the rectangle is the same whether its origin is at the top or the bottom.
    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let rect = imageRect
        return CGRect(
            x: rect.minX / bounds.width, y: rect.minY / bounds.height,
            width: rect.width / bounds.width, height: rect.height / bounds.height
        )
    }

    private func updateHighlights() {
        guard !highlights.isEmpty else {
            dimmingLayer.path = nil
            outlineLayer.path = nil
            return
        }
        let imageRect = imageRect
        let dimming = CGMutablePath()
        dimming.addRect(bounds)
        let outline = CGMutablePath()
        for highlight in highlights {
            // Unit rectangles have a top-left origin; the layer's origin is bottom-left.
            let rect = CGRect(
                x: imageRect.minX + highlight.minX * imageRect.width,
                y: imageRect.maxY - highlight.maxY * imageRect.height,
                width: highlight.width * imageRect.width,
                height: highlight.height * imageRect.height
            ).insetBy(dx: -4, dy: -3)
            dimming.addRoundedRect(in: rect, cornerWidth: 4, cornerHeight: 4)
            outline.addRoundedRect(in: rect, cornerWidth: 4, cornerHeight: 4)
        }
        dimmingLayer.path = dimming
        outlineLayer.path = outline
    }
}
