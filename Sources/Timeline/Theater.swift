import AppKit
import CoreImage.CIFilterBuiltins

/// The space for a recording and the light it throws onto the room. The recording
/// itself stays flat so the text in it can still be selected at its actual position.
final class Theater {
    private var controlsInset: CGFloat?
    private var background: CGColor?
    private(set) var light: TheaterLight?
    var isEnabled: Bool { controlsInset != nil }

    /// Both recordings and pauses move with their own light. Keep it until
    /// the end of a fade out so reversing the switch reuses the same layers.
    func configure(on view: NSView, enabled: Bool, controlsInset: CGFloat, animated: Bool, screen: () -> CGRect) {
        let old = screen()
        self.controlsInset = enabled ? controlsInset : nil
        let new = screen()
        let animate = animated && old != new
        if enabled && light == nil, let layer = view.layer {
            // Keep the room opaque until the fade ends. Otherwise a sharp
            // picture behind a pause shows through during the return trip.
            background = layer.backgroundColor
            layer.backgroundColor = NSColor.black.cgColor
            let light = TheaterLight()
            layer.insertSublayer(light.layer, at: 0)
            self.light = light
        }
        view.needsLayout = true
        CATransaction.begin()
        defer { CATransaction.commit() }
        if !enabled, let light {
            if animate {
                CATransaction.setCompletionBlock { [weak self, weak light] in
                    Task { @MainActor in
                        guard let self, !self.isEnabled, self.light === light else { return }
                        self.removeLight()
                    }
                }
            } else {
                removeLight()
            }
        }
        light?.fade(visible: enabled, animated: animate)
        if animate {
            Self.transition(on: view, from: old, to: new)
        } else {
            view.layer?.removeAnimation(forKey: "theater")
        }
    }

    private func removeLight() {
        light?.layer.superlayer?.backgroundColor = background
        light?.layer.removeFromSuperlayer()
        light = nil
        background = nil
    }

    func available(in bounds: CGRect) -> CGRect {
        guard let controlsInset else { return bounds }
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
/// ceiling uses the top. Each surface uses the images already on screen.
final class TheaterLight {
    let layer = CALayer()
    private let floor = CALayer()
    private let spill = CALayer()
    private let ceiling = CALayer()
    private let edge = CALayer()
    private let vignette = CAGradientLayer()
    private var lastScreen: CGRect?
    // Both views are unflipped. The bottom of a contents rectangle is y = 0.
    private static let bottom = CGRect(x: 0, y: 0, width: 1, height: 0.27)
    private static let top = CGRect(x: 0, y: 0.88, width: 1, height: 0.12)

    /// Each surface sees a fixed strip of the screen. During a pause the
    /// two pictures drift behind it, so the strip samples each at its own scale.
    private struct Surface {
        let layer: CALayer
        let strip: CGRect
        let strength: Float
        let blurRadius: Float
        let overlay = CALayer()

        func crop(of picture: CALayer) -> CGRect {
            let scale = picture.transform.m11
            let inset = (1 - 1 / scale) / 2
            return CGRect(x: inset, y: inset + strip.minY / scale,
                          width: 1 / scale, height: strip.height / scale)
        }

        /// Pause pictures are already blurred. The compositor can blend
        /// them directly without filtering the group on every scroll.
        func setBlending(_ blending: Bool) {
            if blending {
                layer.filters = nil
                overlay.frame = layer.bounds
                layer.addSublayer(overlay)
            } else {
                overlay.removeFromSuperlayer()
                overlay.contents = nil
                let blur = CIFilter.gaussianBlur()
                blur.radius = blurRadius
                layer.filters = [blur]
                layer.contentsRect = strip
                layer.opacity = strength
            }
        }
    }

    private let surfaces: [Surface]
    private var isBlending: Bool?

    init() {
        surfaces = [
            Surface(layer: spill, strip: Self.bottom, strength: 0.26, blurRadius: 32),
            Surface(layer: floor, strip: Self.bottom, strength: 0.54, blurRadius: 3),
            Surface(layer: ceiling, strip: Self.top, strength: 0.36, blurRadius: 32),
        ]
        layer.opacity = 0
        for surface in surfaces {
            let fade = CAGradientLayer()
            fade.startPoint = CGPoint(x: 0.5, y: 0)
            fade.endPoint = CGPoint(x: 0.5, y: 1)
            fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.4).cgColor, NSColor.clear.cgColor]
            fade.locations = [0, 0.36, 1]
            surface.layer.mask = fade
            surface.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
            layer.addSublayer(surface.layer)
        }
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

    /// Take only the layers that carry pictures. Captions, selections and
    /// controls never enter the reflection.
    func show(_ picture: CALayer, blending next: CALayer? = nil, dimming: Float = 0) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let blending = next != nil
        if isBlending != blending {
            for surface in surfaces { surface.setBlending(blending) }
            isBlending = blending
        }
        layer.isHidden = picture.contents == nil && next?.contents == nil
        for surface in surfaces {
            surface.layer.contents = picture.contents
            if let next {
                surface.layer.contentsRect = surface.crop(of: picture)
                surface.layer.opacity = surface.strength * (1 - dimming)
                surface.overlay.contents = next.contents
                surface.overlay.contentsRect = surface.crop(of: next)
                surface.overlay.opacity = next.opacity
            }
        }
    }

    func layout(screen: CGRect, bounds: CGRect) {
        guard !screen.isEmpty, lastScreen != screen || layer.frame != bounds else { return }
        lastScreen = screen
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.frame = bounds
        edge.frame = screen.insetBy(dx: -1, dy: -1)
        let gap = min(12, screen.height * 0.015)
        // Grow the floor with the picture even when its destination fills the view.
        let depth = screen.height * Self.bottom.height
        // Mirror the bottom edge. Perspective widens the reflection toward the
        // viewer, with the near edge of the screen fixed at the back of the floor.
        floor.bounds = CGRect(x: 0, y: 0, width: screen.width, height: depth)
        floor.position = CGPoint(x: screen.midX, y: screen.minY - gap)
        var perspective = CATransform3DMakeScale(1, -0.85, 1)
        perspective.m24 = -0.15 / depth
        floor.transform = perspective

        spill.bounds = CGRect(x: 0, y: 0, width: screen.width * 1.13, height: depth * 1.3)
        spill.position = floor.position
        spill.transform = CATransform3DMakeScale(1, -1, 1)

        ceiling.bounds = CGRect(x: 0, y: 0, width: screen.width * 1.13, height: screen.height * Self.top.height)
        ceiling.position = CGPoint(x: screen.midX, y: screen.maxY + gap)

        // On exit the screen fills the view, but the transition still brings
        // the light outside those bounds into sight. Fade its sides there too.
        let bottom = spill.position.y - spill.bounds.height
        let top = ceiling.position.y + ceiling.bounds.height
        vignette.frame = CGRect(x: screen.midX - spill.bounds.width / 2, y: bottom,
                                width: spill.bounds.width, height: top - bottom)

        // Autoresizing rounds fractional bounds on each resize. Keep both
        // pictures aligned with each other and with their shared mask.
        for surface in surfaces {
            surface.layer.mask?.frame = surface.layer.bounds
            surface.overlay.frame = surface.layer.bounds
        }
    }
}
