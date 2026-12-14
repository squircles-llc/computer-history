import AppKit

/// The soft edge along the bottom of the overlay that the timeline sits on: what is behind
/// is blurred more and more toward the screen's edge and tinted, and the effect ends at
/// the top without a line. Like the system's scroll edge effect it turns light or dark
/// with what is really behind it, a recorded picture and the live desktop alike: the
/// window server measures the brightness there and reports it (`BackdropBrightness`), so
/// no picture of the screen is needed.
///
/// AppKit offers the scroll edge effect only behind a title bar or split view accessory
/// over a scroll view, and there the soft style draws nothing behind the bar itself (see
/// "The scroll edge effect outside a scroll view" in `Lessons.md`). This view is built
/// from the same private parts as the system's: a backdrop layer with the variable blur
/// filter. Without those parts only the tint is drawn, and the edge stays dark.
final class TimelineEdgeEffectView: NSView {
    /// The blur radius at the screen's edge, in points.
    private static let blurRadius = 4.0

    private let blurLayer = TimelineEdgeEffectView.makeBlurLayer()
    private let tintLayer = CAGradientLayer()
    private var displayOptionsObservation: (any NSObjectProtocol)?
    private var tone = BackdropTone()
    private var brightness: BackdropBrightness?
    /// Called when the edge has changed between light and dark.
    var onToneChange: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = CALayer()
        wantsLayer = true
        if let blurLayer {
            layer?.addSublayer(blurLayer)
            brightness = BackdropBrightness(layer: blurLayer) { [weak self] in self?.adapt(toBrightness: $0) }
        }
        tintLayer.locations = [0, 0.5, 1]
        layer?.addSublayer(tintLayer)
        appearance = NSAppearance(named: .darkAqua)
        updateTint()
        displayOptionsObservation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTint() }
        }
    }

    /// Whether the edge is light, with dark content on it.
    var isLight: Bool { tone.isLight }

    /// Turns the edge light or dark if the brightness under it, from 0 to 1, is clearly
    /// the other one.
    func adapt(toBrightness brightness: Double) {
        let wasLight = tone.isLight
        tone.adapt(toBrightness: brightness)
        guard tone.isLight != wasLight else { return }
        appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
        updateTint()
        onToneChange?()
    }

    /// Has the window server measure again.
    func measure() {
        brightness?.measure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blurLayer?.frame = bounds
        tintLayer.frame = bounds
        CATransaction.commit()
    }

    // The edge is scenery: clicks and scrolls go to what is behind or on top of it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// A veil of the edge's own shade, strongest at the screen's edge, that gives the
    /// timeline an even ground whatever the blurred picture shows.
    private func updateTint() {
        let shade: NSColor = isLight ? .white : .black
        // With Reduce Transparency the blur goes and the veil is nearly solid instead.
        let isOpaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        blurLayer?.isHidden = isOpaque
        let strength = isOpaque ? 0.92 : isLight ? 0.5 : 0.45
        tintLayer.colors = [strength, strength * 0.6, 0].map { shade.withAlphaComponent($0).cgColor }
    }

    /// A layer that blurs what is behind it, the desktop behind the window included:
    /// fully along its bottom and less and less toward its top.
    private static func makeBlurLayer() -> CALayer? {
        guard let layerClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              let filter = filterClass.perform(NSSelectorFromString("filterWithType:"), with: "variableBlur")?
                  .takeUnretainedValue() as? NSObject,
              let mask = blurMask
        else { return nil }
        filter.setValue(blurRadius, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        filter.setValue(mask, forKey: "inputMaskImage")
        let layer = layerClass.init()
        layer.filters = [filter]
        layer.setValue(true, forKey: "windowServerAware")
        // A backdrop layer samples what is behind it at a reduced scale unless told
        // otherwise, which softens everything under it at once, the top of the edge
        // included, and shows as a line where the edge begins.
        layer.setValue(1.0, forKey: "scale")
        return layer
    }

    /// How much of the blur radius applies at each height: all of it only at the very
    /// bottom, falling away quickly at first and then ever more slowly to none at the
    /// top, so that the blur sets in without a visible step on so low an edge.
    private static var blurMask: CGImage? {
        guard let context = CGContext(
            data: nil, width: 4, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let gradient = CGGradient(
            colorsSpace: nil,
            colors: [1, 0.7, 0.4, 0.18, 0.05, 0].map { NSColor.black.withAlphaComponent($0).cgColor } as CFArray,
            locations: [0, 0.2, 0.4, 0.6, 0.8, 1]
        ) else { return nil }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 128), options: [])
        return context.makeImage()
    }
}
