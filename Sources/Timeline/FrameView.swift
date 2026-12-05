import AppKit
import VisionKit

/// Shows a recorded frame, lets its text be selected, and highlights search matches.
final class FrameView: NSView {
    private let imageLayer = CALayer()
    private let dimmingLayer = CAShapeLayer()
    private let outlineLayer = CAShapeLayer()
    private let textOverlay = ImageAnalysisOverlayView()
    private let analyzer = ImageAnalyzer()
    private var analysisTask: Task<Void, Never>?

    private(set) var image: CGImage?
    /// Unit rectangles (top-left origin) of the text to call out, typically search matches.
    var highlights: [CGRect] = [] { didSet { updateHighlights() } }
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
        dimmingLayer.fillColor = NSColor(white: 0, alpha: 0.35).cgColor
        outlineLayer.fillColor = nil
        outlineLayer.strokeColor = NSColor(srgbRed: 1, green: 0.84, blue: 0.3, alpha: 1).cgColor
        outlineLayer.lineWidth = 2
        for sublayer in [imageLayer, dimmingLayer, outlineLayer] { layer?.addSublayer(sublayer) }
        textOverlay.preferredInteractionTypes = .textSelection
        // No Live Text button in the corner, where it would sit under the timeline controls.
        // The overlay has its own button for what it does (`isSelectableTextHighlighted`).
        textOverlay.isSupplementaryInterfaceHidden = true
        addSubview(textOverlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows an image. Text selection becomes available shortly after the image settles,
    /// so that scrubbing does not analyze every frame passing by.
    func show(_ image: CGImage?) {
        self.image = image
        imageLayer.contents = image
        textOverlay.analysis = nil
        analysisTask?.cancel()
        needsLayout = true
        guard let image else { return }
        analysisTask = Task { [analyzer, weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled,
                  let analysis = try? await analyzer.analyze(image, orientation: .up, configuration: .init(.text)),
                  !Task.isCancelled, self?.image === image else { return }
            guard let self else { return }
            textOverlay.analysis = analysis
            // A new analysis starts without the highlight; put it back if it is switched on.
            textOverlay.selectableItemsHighlighted = isSelectableTextHighlighted
        }
    }

    /// The part of the view covered by the image.
    private var imageRect: CGRect {
        guard let image, image.width > 0, image.height > 0 else { return bounds }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    override func layout() {
        super.layout()
        imageLayer.frame = bounds
        dimmingLayer.frame = bounds
        outlineLayer.frame = bounds
        textOverlay.frame = imageRect
        updateHighlights()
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
