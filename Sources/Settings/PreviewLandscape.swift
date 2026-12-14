import AppKit

/// Desktop light for the examples, and separate artwork for the record and website.
final class PreviewLandscape: NSView {
    /// The light of the Catalina wallpaper at four times of day, from first to last.
    /// Each is a BlurHash of four by three components, drawn at the size it is shown at.
    enum Wallpaper: CaseIterable {
        case morning, afternoon, dusk, night

        var hash: BlurHash {
            let string = switch self {
            case .morning: "LoDTbZj]t8f5?wj]t8ayxwayadbH"
            case .afternoon: "LSC$}|E2tSWB~qM|xaRkpJjEs+Rk"
            case .dusk: "LE6bG.ITo#oI-@RPj]j?byacV?bH"
            case .night: "L73]fwyFtooeyGtTo$ogMxadVqay"
            }
            guard let hash = BlurHash(string) else { preconditionFailure("The wallpaper's BlurHash is not one.") }
            return hash
        }

        private struct Key: Hashable {
            let wallpaper: Wallpaper, width: Int, height: Int
        }

        /// A pane shows the same few sizes again each time it opens. A window that is
        /// resized or moved between displays asks for others, and the first are let go.
        private static var pictures: [Key: CGImage] = [:]

        /// The light at a size in points, drawn once for each size in pixels.
        func image(size: NSSize, scale: CGFloat) -> CGImage? {
            let key = Key(wallpaper: self, width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)))
            if let picture = Self.pictures[key] { return picture }
            guard let picture = hash.image(width: key.width, height: key.height) else { return nil }
            if Self.pictures.count >= 16 { Self.pictures.removeAll() }
            Self.pictures[key] = picture
            return picture
        }

        func draw(in rect: NSRect, scale: CGFloat) {
            guard let context = NSGraphicsContext.current?.cgContext, let picture = image(size: rect.size, scale: scale) else { return }
            context.draw(picture, in: rect)
        }
    }

    enum Sky {
        case day, sunset, twilight, moonlight

        func wallpaper(dark: Bool) -> Wallpaper {
            switch (self, dark) {
            case (.day, false): .morning
            case (.sunset, false): .afternoon
            case (.twilight, false), (.day, true), (.sunset, true): .dusk
            case (.moonlight, _), (.twilight, true): .night
            }
        }

        /// Zenith, horizon, distant hills, water and shore, from back to front.
        fileprivate func palette(dark: Bool) -> [NSColor] {
            let colors: [Int] = switch (self, dark) {
            case (.day, false): [0x50B6F1, 0xD5F6F4, 0x719FD5, 0x34B8CA, 0x146985]
            case (.sunset, false): [0x9985EC, 0xFFD5A1, 0xD88796, 0xF59177, 0x594189]
            case (.twilight, false): [0x6E86EB, 0xFFCFDF, 0x996CCD, 0x8994ED, 0x48338B]
            case (.moonlight, false): [0x394599, 0xFFBBA4, 0x995DA1, 0x5967CE, 0x2E286B]
            case (.day, true): [0x09265B, 0x76CFEE, 0x216899, 0x217FA9, 0x0B3B60]
            case (.sunset, true): [0x34245D, 0xFFAA86, 0xAD5979, 0xC06179, 0x40244D]
            case (.twilight, true): [0x1B1954, 0x9889ED, 0x5351A3, 0x515CC9, 0x211E61]
            case (.moonlight, true): [0x091540, 0xCC7298, 0x603F97, 0x384395, 0x141544]
            }
            return colors.map { rgb in
                NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
            }
        }
    }

    private let sky: Sky

    init(sky: Sky) {
        self.sky = sky
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        sky.wallpaper(dark: dark).draw(in: bounds, scale: window?.backingScaleFactor ?? 2)
    }

    /// A complete picture, including the part outside the viewport of a moving timeline.
    /// The same drawing can stand in for a frame read by the search grid.
    static func image(
        sky: Sky, size: NSSize, scale: CGFloat, dark: Bool, foreground: () -> Void
    ) -> CGImage? {
        image(size: size, scale: scale) {
            sky.wallpaper(dark: dark).draw(in: NSRect(origin: .zero, size: size), scale: scale)
            foreground()
        }
    }

    /// A picture on nothing, for what lies over a light that changes.
    static func image(size: NSSize, scale: CGFloat, draw: () -> Void) -> CGImage? {
        guard size.width > 0, size.height > 0, let context = CGContext(
            data: nil, width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    static let albumCover: CGImage? = {
        let size = NSSize(width: 96, height: 96)
        return image(size: size, scale: 2) { paint(sky: .sunset, sun: 0.68, size: size, dark: false) }
    }()

    static func paint(sky: Sky, sun position: CGFloat, size: NSSize, dark: Bool) {
        let w = size.width, h = size.height
        guard w > 0 && h > 0 else { return }
        let colors = sky.palette(dark: dark)
        let horizon = h * 0.38
        let water = NSRect(x: 0, y: 0, width: w, height: horizon)
        NSGradient(starting: colors[1], ending: colors[0])?.draw(in: NSRect(x: 0, y: horizon, width: w, height: h - horizon), angle: 90)
        NSGradient(starting: colors[3], ending: colors[1])?.draw(in: water, angle: 90)

        if sky == .moonlight {
            let stars: [(CGFloat, CGFloat, CGFloat)] = [
                (0.04, 15, 0.6), (0.09, 29, 1.1), (0.13, 25, 0.55), (0.21, 9, 0.8),
                (0.34, 19, 0.6), (0.39, 31, 0.65), (0.47, 12, 1.1), (0.52, 23, 0.55),
                (0.65, 28, 0.9), (0.68, 11, 0.55), (0.77, 17, 0.8), (0.84, 28, 0.55),
            ]
            for (x, inset, radius) in stars {
                NSColor.white.withAlphaComponent(radius * 0.8).setFill()
                NSBezierPath(ovalIn: NSRect(x: w * x - radius, y: h - inset - radius, width: radius * 2, height: radius * 2)).fill()
            }
        }
        let sun = NSPoint(x: position * w, y: h * 0.74)
        let radius = min(h * 0.108, w * 0.056)
        let glow = NSColor.white.withAlphaComponent(dark ? 0.26 : 0.52)
        NSGradient(starting: glow, ending: .white.withAlphaComponent(0))?.draw(
            fromCenter: sun, radius: radius, toCenter: sun, radius: radius * 4, options: []
        )
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(ovalIn: NSRect(x: sun.x - radius, y: sun.y - radius, width: 2 * radius, height: 2 * radius)).fill()

        // The reflection breaks into shorter ripples toward the foreground.
        for i in 0..<9 {
            let length = radius * (2.1 - CGFloat(i) * 0.17)
            let x = sun.x - length / 2 + sin(CGFloat(i) * 2) * radius * 0.28
            NSColor.white.withAlphaComponent(0.7 - CGFloat(i) * 0.06).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: horizon - CGFloat(i + 1) * h * 0.034, width: length, height: 1.2), xRadius: 0.6, yRadius: 0.6).fill()
        }

        // Overlapping headlands. Each pair of control points describes a slope from
        // the edge of the picture down to its reflection in the bay.
        func cape(right: Bool, top: CGFloat, foot: CGFloat, reach: CGFloat, color: NSColor) {
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: (right ? 1 - x : x) * w, y: y * h) }
            let rise = top - foot
            let path = NSBezierPath()
            path.move(to: point(0, top))
            path.curve(to: point(reach * 0.52, foot + rise * 0.45),
                       controlPoint1: point(reach * 0.23, top - rise * 0.12), controlPoint2: point(reach * 0.26, foot + rise * 0.28))
            path.curve(to: point(reach, foot), controlPoint1: point(reach * 0.8, foot + rise * 0.6), controlPoint2: point(reach * 0.85, foot))
            path.line(to: point(0, foot))
            path.close()
            color.setFill()
            path.fill()
        }
        cape(right: false, top: 0.72, foot: 0.37, reach: 0.62, color: colors[2].withAlphaComponent(0.38))
        cape(right: true, top: 0.58, foot: 0.365, reach: 0.56, color: colors[2].withAlphaComponent(0.65))
        cape(right: false, top: 0.59, foot: 0.31, reach: 0.41, color: colors[2])
        cape(right: true, top: 0.42, foot: 0.22, reach: 0.34, color: colors[4].withAlphaComponent(0.72))
        cape(right: false, top: 0.41, foot: 0, reach: 0.52, color: colors[4])
        cape(right: true, top: 0.26, foot: 0, reach: 0.31, color: colors[4])
    }
}
