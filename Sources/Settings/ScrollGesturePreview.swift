import AppKit

/// The keyboard and trackpad beside the timeline. Both sample the same display clock.
final class ScrollGesturePreview: NSView {
    /// One pose of the demonstration. The distance behind a finger is signed so the
    /// trail changes sides on the way back.
    struct Step: Equatable {
        private typealias Position = PreviewTimeline.Position
        private static let start: TimeInterval = 0.92
        private static let end = start + Position.duration
        static let duration = end + 1.40
        let held: CGFloat
        let visibility: CGFloat
        let contact: CGFloat
        let position: CGFloat
        let trail: CGFloat
        let overlay: CGFloat
        var showsDirection = false

        var timeline: PreviewTimeline.Position {
            PreviewTimeline.Position(secondsBack: Position.distance * position, opacity: overlay)
        }

        static let still = Step(held: 1, visibility: 1, contact: 1, position: 0.5, trail: 0, overlay: 1, showsDirection: true)

        /// Ease both ends of each stroke, leaving the dots in contact through the turn.
        static func at(_ elapsed: TimeInterval) -> Step {
            let time = elapsed.truncatingRemainder(dividingBy: duration)
            func ramp(_ start: Double, _ end: Double, at instant: Double) -> Double {
                let t = min(1, max(0, (instant - start) / (end - start)))
                return t * t * (3 - 2 * t)
            }
            func position(at instant: Double) -> Double {
                Position.progress(at: min(Position.duration, max(0, instant - start)))
            }
            // A scroll opens the timeline. Laying fingers on the pad alone does not.
            // Leave the keys down for 0.30 s with the strip fully visible so the
            // opening and the release can be seen as separate parts of one stroke.
            let distance = position(at: time)
            let moving = (start..<end).contains(time)
            return Step(
                held: ramp(0.50, 0.70, at: time) - ramp(1.52, 1.72, at: time),
                visibility: ramp(0.28, 0.50, at: time) - ramp(end + 0.65, end + 1.00, at: time),
                contact: ramp(0.72, start, at: time) - ramp(end, end + 0.23, at: time),
                position: distance, trail: moving ? distance - position(at: time - 0.1) : 0,
                overlay: ramp(1.02, 1.22, at: time) - ramp(end + 0.26, end + 0.53, at: time)
            )
        }
    }

    private let fingers: Trackpad
    private let display = NSView()
    var step: Step { fingers.step }

    init(apps: AppCatalog, motion: Motion, strings: SettingsStrings, recording: PreviewDesktop) {
        let fingers = Trackpad(strings: strings)
        self.fingers = fingers
        let screen = PreviewTimeline(apps: apps, motion: motion, recording: recording) { elapsed in
            let step = elapsed.map(Step.at) ?? .still
            if fingers.step != step { fingers.step = step }
            return step.timeline
        }
        super.init(frame: .zero)
        // Scale the entire screen together, including the icons, ticks and glass controls.
        display.autoresizesSubviews = false
        display.wantsLayer = true
        display.layer?.cornerCurve = .continuous
        display.layer?.cornerRadius = 16
        display.layer?.masksToBounds = true
        screen.frame = NSRect(origin: .zero, size: PreviewDesktop.size)
        display.addSubview(screen)
        for view in [fingers, display] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 202),
            fingers.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            fingers.widthAnchor.constraint(equalToConstant: 150),
            fingers.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            fingers.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            display.leadingAnchor.constraint(equalTo: fingers.trailingAnchor, constant: 8),
            display.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            display.centerYAnchor.constraint(equalTo: fingers.centerYAnchor),
            display.heightAnchor.constraint(equalTo: display.widthAnchor, multiplier: PreviewDesktop.size.height / PreviewDesktop.size.width),
        ])
    }

    override func layout() {
        super.layout()
        if display.bounds.size != PreviewDesktop.size {
            display.bounds = NSRect(origin: .zero, size: PreviewDesktop.size)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The keys keep their physical order and the gesture follows the strip in every language.
    private final class Trackpad: NSView {
        var step = Step.still { didSet { needsDisplay = true } }
        private let legends: [String]
        private let symbols = ["control", "option"].map { LayeredSymbol.system($0).adding(.init(pointSize: 10, weight: .regular)) }

        init(strings: SettingsStrings) {
            legends = [strings(.controlKey), strings(.optionKey)].map { $0.lowercased(with: strings.locale) }
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            drawKeys(dark: dark)
            let pad = NSRect(x: bounds.midX - 48.5, y: bounds.midY - 69, width: 97, height: 73.5)
            let outline = NSBezierPath(roundedRect: pad, xRadius: 9, yRadius: 9)
            outline.lineWidth = 2
            (dark ? NSColor.white : .black).withAlphaComponent(0.25).setStroke()
            outline.stroke()
            guard step.visibility > 0 else { return }

            let blue = NSColor(srgbRed: 0, green: (dark ? 67 : 78) / 255.0, blue: (dark ? 164 : 174) / 255.0, alpha: 1)
            // The strip moves right to show earlier moments. Centre the two-finger
            // stroke across the pad, keeping the height and travel of a scroll gesture.
            let travel = pad.height * 0.43
            let x = pad.midX + (step.position - 0.5) * travel
            let y = pad.maxY - pad.height * 0.28
            for offset: CGFloat in [-8, 8] {
                drawFinger(at: NSPoint(x: x + offset, y: y), blue: blue, trail: step.trail * travel)
            }
            if step.showsDirection {
                let arrow = LayeredSymbol.system("arrow.right").adding(.init(pointSize: 17, weight: .medium))
                    .adding(.init(hierarchicalColor: .labelColor))
                arrow.draw(at: NSPoint(x: pad.midX - arrow.size.width / 2, y: pad.minY + pad.height * 0.31 - arrow.size.height / 2),
                           from: .zero, operation: .sourceOver, fraction: 1)
            }
        }

        /// The face moves toward a fixed bottom edge. Resolve the fills in the drawing
        /// appearance so switching between light and dark also changes a held key.
        private func drawKeys(dark: Bool) {
            let font = NSFont.systemFont(ofSize: 9, weight: .regular)
            let longest = legends.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            let width = min((bounds.width - 18) / 2, max(44, (longest + 14).rounded(.up)))
            let fitted = NSFont.systemFont(ofSize: font.pointSize * min(1, (width - 14) / max(1, longest)), weight: .regular)
            let background = NSColor.controlBackgroundColor
            let face = background.blended(withFraction: dark ? 0.16 : 0, of: .white) ?? background
            for (index, legend) in legends.enumerated() {
                let x = index == 0 ? bounds.midX - 4 - width : bounds.midX + 4
                let base = NSRect(x: x, y: bounds.midY + 24, width: width, height: 43)
                NSColor.black.withAlphaComponent(dark ? 0.6 : 0.22).setFill()
                NSBezierPath(roundedRect: base, xRadius: 7, yRadius: 7).fill()
                let rect = base.offsetBy(dx: 0, dy: 3 - 2.5 * step.held)
                let cap = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
                (face.blended(withFraction: step.held * (dark ? 0.26 : 0.16), of: .black) ?? face).setFill()
                cap.fill()
                NSColor.labelColor.withAlphaComponent(0.16).setStroke()
                cap.lineWidth = 0.75
                cap.stroke()
                // The two keys left of the space bar have both legends on the left.
                let left = rect.minX + 7
                let symbol = symbols[index].adding(.init(hierarchicalColor: .labelColor))
                symbol.draw(at: NSPoint(x: left - symbol.alignmentRect.minX, y: rect.maxY - symbol.size.height / 2 - 10.5),
                            from: .zero, operation: .sourceOver, fraction: 1)
                let size = (legend as NSString).size(withAttributes: [.font: fitted])
                let origin = NSPoint(x: left, y: rect.minY + 10 - size.height / 2)
                (legend as NSString).draw(at: origin, withAttributes: [.font: fitted, .foregroundColor: NSColor.labelColor])
            }
        }

        /// The rim narrows as the ring fills. Only the part swept outside the disc
        /// carries a shadow, so motion never changes the colour of the contact itself.
        private func drawFinger(at center: NSPoint, blue: NSColor, trail: CGFloat) {
            let radius = 6.5 - 0.75 * step.contact
            let rect = NSRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
            if trail != 0 {
                let shadow = NSBezierPath(roundedRect: rect.union(rect.offsetBy(dx: -trail, dy: 0)), xRadius: radius, yRadius: radius)
                shadow.append(NSBezierPath(ovalIn: rect))
                shadow.windingRule = .evenOdd
                let start = NSPoint(x: center.x - (trail > 0 ? radius : -radius), y: center.y)
                NSGraphicsContext.saveGraphicsState()
                shadow.addClip()
                NSGradient(starting: .black.withAlphaComponent(0.35), ending: .black.withAlphaComponent(0))?
                    .draw(from: start, to: NSPoint(x: start.x - trail, y: center.y), options: [.drawsBeforeStartingLocation])
                NSGraphicsContext.restoreGraphicsState()
            }
            let rim = 1 - 0.5 * step.contact
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: rim / 2, dy: rim / 2))
            let fill = NSColor.black.blended(withFraction: step.contact, of: blue) ?? blue
            fill.withAlphaComponent(step.visibility * (0.20 + 0.47 * step.contact)).setFill()
            path.fill()
            let border = blue.blended(withFraction: step.contact * 0.42, of: .black) ?? blue
            border.withAlphaComponent(step.visibility * 0.6).setStroke()
            path.lineWidth = rim
            path.stroke()
        }
    }
}
