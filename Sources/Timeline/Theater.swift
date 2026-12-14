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

    /// The sublayer transform that shows what lies at `new` at `old`.
    static func transform(of layer: CALayer, placing new: CGRect, at old: CGRect) -> CATransform3D {
        let sx = old.width / new.width, sy = old.height / new.height
        var start = CATransform3DMakeScale(sx, sy, 1)
        // The sublayer transform acts around the backing layer’s anchor. AppKit
        // can place that anchor at the origin even when the picture is centered.
        let x = layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x
        let y = layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y
        start.m41 = old.midX - x - (new.midX - x) * sx
        start.m42 = old.midY - y - (new.midY - y) * sy
        return start
    }

    /// One transform carries the image, outlines and VisionKit's own layers together.
    /// Its destination is identity, so neither coordinates nor type stay transformed.
    static func transition(on view: NSView, from old: CGRect, to new: CGRect) {
        guard let layer = view.layer, !new.isEmpty, !old.isEmpty, old != new else { return }
        var start = transform(of: layer, placing: new, at: old)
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

/// A flat mirror puts the virtual screen directly below the real one.
/// Light scattered by the room spreads independently of the reflection.
final class TheaterLight {
    let layer = CALayer()
    private let diffuse = TheaterDiffuse()
    private let reflection = CALayer()
    private let strip = CALayer()
    private static let blurRadius: CGFloat = 18
    private let overlay = CALayer()
    private let edge = CALayer()
    private var lastScreen: CGRect?
    // Both views are unflipped. The bottom of a contents rectangle is y = 0.
    private static let bottom = CGRect(x: 0, y: 0, width: 1, height: 0.27)

    init() {
        layer.opacity = 0
        layer.addSublayer(diffuse.ceiling.layer)
        layer.addSublayer(diffuse.floor.layer)

        let fade = CAGradientLayer()
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.48).cgColor, NSColor.clear.cgColor]
        fade.locations = [0, 0.31, 0.96]
        reflection.mask = fade
        reflection.anchorPoint = CGPoint(x: 0.5, y: 0)
        reflection.transform = CATransform3DMakeScale(1, -1, 1)
        // Mix the small glossy component over the matte surface. An additive
        // filter can round dark colors to eight bits in linear light before
        // the display transfer function, leaving visible bands in the fade.
        reflection.contentsFormat = .RGBA16Float
        let blur = CIFilter.gaussianBlur()
        blur.radius = Float(Self.blurRadius)
        reflection.filters = [blur]
        strip.contentsRect = Self.bottom
        reflection.addSublayer(strip)
        layer.addSublayer(reflection)

        edge.borderWidth = 1
        edge.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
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

    struct Blend {
        let after: CGImage?
        let beforeScale: CGFloat
        let afterScale: CGFloat
        let mix: Float
        let dimming: Float
    }

    /// During a pause each picture moves behind the same mirrored strip.
    private static func crop(scale: CGFloat) -> CGRect {
        let inset = (1 - 1 / scale) / 2
        return CGRect(x: inset, y: inset, width: 1 / scale, height: bottom.height / scale)
    }

    /// Only source pictures light the room. Captions, selections and
    /// controls never enter the reflection.
    func show(_ picture: CGImage?, blending blend: Blend? = nil) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.isHidden = picture == nil && blend?.after == nil
        diffuse.show(picture, blending: blend?.after, mix: blend?.mix ?? 0, dimming: blend?.dimming ?? 0)
        strip.contents = picture
        reflection.opacity = 0.18 * (1 - (blend?.dimming ?? 0))
        if let blend {
            if overlay.superlayer == nil { strip.addSublayer(overlay) }
            strip.contentsRect = Self.crop(scale: blend.beforeScale)
            overlay.contents = blend.after
            overlay.contentsRect = Self.crop(scale: blend.afterScale)
            overlay.opacity = blend.mix
        } else if overlay.superlayer != nil {
            overlay.removeFromSuperlayer()
            overlay.contents = nil
            strip.contentsRect = Self.bottom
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
        diffuse.layout(screen: screen, bounds: bounds, exiting: layer.opacity == 0)

        // The floor bisects the distance between the two lower edges.
        let gap = TheaterDiffuse.Plane.floorGap(screen)
        reflection.position = CGPoint(x: screen.midX, y: screen.minY - 2 * gap)
        // Keep the picture at its projected width. Give the blur transparent
        // space on both sides before applying the fade, including in a pause.
        let margin = 4 * Self.blurRadius
        strip.frame = CGRect(x: margin, y: 0, width: screen.width, height: screen.height * Self.bottom.height)
        reflection.bounds = CGRect(x: 0, y: 0, width: screen.width + 2 * margin, height: strip.bounds.height)
        reflection.mask?.frame = reflection.bounds
        overlay.frame = strip.bounds
    }
}
