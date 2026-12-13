import AppKit
import CoreImage.CIFilterBuiltins

/// The space for a recording and the light it throws onto the room. The recording
/// itself stays flat so the text in it can still be selected at its actual position.
struct Theater {
    let controlsInset: CGFloat

    func available(in bounds: CGRect) -> CGRect {
        let top = (bounds.height * 0.055).rounded()
        let sides = (bounds.width * 0.045).rounded()
        let floor = min(bounds.height * 0.8, max(controlsInset + 22, (bounds.height * 0.20).rounded()))
        return CGRect(x: bounds.minX + sides, y: bounds.minY + floor,
                      width: bounds.width - 2 * sides, height: bounds.height - floor - top)
    }

    // Keep the reflection in step with the picture as it moves away or comes forward.
    static let duration = 0.75
    static let easing = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.6, 1)

    /// One transform carries the image, outlines and VisionKit's own layers together.
    /// Its destination is identity, so neither coordinates nor type stay transformed.
    static func transition(on view: NSView, from old: CGRect, to new: CGRect) {
        guard let layer = view.layer, !new.isEmpty, !old.isEmpty, old != new else { return }
        let sx = old.width / new.width, sy = old.height / new.height
        var start = CATransform3DMakeScale(sx, sy, 1)
        // The sublayer transform acts around the backing layer’s anchor. AppKit
        // can place that anchor at the origin even when the picture is centered.
        let x = layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x
        let y = layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y
        start.m41 = old.midX - x - (new.midX - x) * sx
        start.m42 = old.midY - y - (new.midY - y) * sy
        if layer.animation(forKey: "theater") != nil, let visible = layer.presentation() {
            start = CATransform3DConcat(start, visible.sublayerTransform)
        }
        let animation = CABasicAnimation(keyPath: "sublayerTransform")
        animation.fromValue = start
        animation.toValue = CATransform3DIdentity
        animation.duration = duration
        animation.timingFunction = easing
        layer.add(animation, forKey: "theater")
    }
}

/// The floor and its diffuse spill share the bottom strip of the picture. The
/// ceiling uses the top. All three layers refer to the frame already on screen.
final class TheaterLight {
    let layer = CALayer()
    private let floor = CALayer()
    private let spill = CALayer()
    private let ceiling = CALayer()
    private let edge = CALayer()
    private let vignette = CAGradientLayer()
    private var lastScreen: CGRect?

    init() {
        layer.opacity = 0
        for surface in [spill, floor, ceiling] {
            let fade = CAGradientLayer()
            fade.startPoint = CGPoint(x: 0.5, y: 0)
            fade.endPoint = CGPoint(x: 0.5, y: 1)
            fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.4).cgColor, NSColor.clear.cgColor]
            fade.locations = [0, 0.36, 1]
            surface.mask = fade
            surface.anchorPoint = CGPoint(x: 0.5, y: 0)
            let blur = CIFilter.gaussianBlur()
            blur.radius = surface === floor ? 3 : 32
            surface.filters = [blur]
            layer.addSublayer(surface)
        }
        floor.opacity = 0.54
        spill.opacity = 0.26
        ceiling.opacity = 0.36
        edge.borderWidth = 1
        edge.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        // Let the sides of the room disappear into shadow without a second
        // bright outline along the edge of the spill.
        vignette.startPoint = CGPoint(x: 0, y: 0.5)
        vignette.endPoint = CGPoint(x: 1, y: 0.5)
        vignette.colors = [NSColor.black.cgColor, NSColor.clear.cgColor, NSColor.clear.cgColor, NSColor.black.cgColor]
        vignette.locations = [0, 0.21, 0.79, 1]
        layer.addSublayer(vignette)
        layer.addSublayer(edge)
    }

    func fade(visible: Bool, animated: Bool) {
        let opacity: Float = visible ? 1 : 0
        let start = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.opacity = opacity
        layer.removeAnimation(forKey: "light")
        if animated && opacity != start {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = start
            fade.toValue = opacity
            fade.duration = Theater.duration
            fade.timingFunction = Theater.easing
            layer.add(fade, forKey: "light")
        }
    }

    func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.isHidden = image == nil
        floor.contents = image
        ceiling.contents = image
        spill.contents = image
    }

    func layout(screen: CGRect, bounds: CGRect) {
        guard !screen.isEmpty, lastScreen != screen || layer.frame != bounds else { return }
        lastScreen = screen
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.frame = bounds
        vignette.frame = CGRect(x: screen.minX - screen.width * 0.065, y: 0, width: screen.width * 1.13, height: bounds.height)
        edge.frame = screen.insetBy(dx: -1, dy: -1)
        let gap = min(12, screen.height * 0.015)
        // Grow the floor with the picture even when its destination fills the view.
        let depth = screen.height * 0.27
        // Mirror the bottom edge. Perspective widens the reflection toward the
        // viewer, with the near edge of the screen fixed at the back of the floor.
        let fraction = depth / screen.height
        // FrameView is unflipped. The bottom of its contents rectangle is y = 0.
        floor.contentsRect = CGRect(x: 0, y: 0, width: 1, height: fraction)
        floor.bounds = CGRect(x: 0, y: 0, width: screen.width, height: depth)
        floor.mask?.frame = floor.bounds
        floor.position = CGPoint(x: screen.midX, y: screen.minY - gap)
        var perspective = CATransform3DMakeScale(1, -0.85, 1)
        perspective.m24 = -0.15 / depth
        floor.transform = perspective

        spill.contentsRect = floor.contentsRect
        spill.bounds = CGRect(x: 0, y: 0, width: screen.width * 1.13, height: depth * 1.3)
        spill.mask?.frame = spill.bounds
        spill.position = floor.position
        spill.transform = CATransform3DMakeScale(1, -1, 1)

        ceiling.contentsRect = CGRect(x: 0, y: 0.88, width: 1, height: 0.12)
        ceiling.bounds = CGRect(x: 0, y: 0, width: screen.width * 1.13, height: screen.height * 0.12)
        ceiling.mask?.frame = ceiling.bounds
        ceiling.position = CGPoint(x: screen.midX, y: screen.maxY + gap)
    }
}
