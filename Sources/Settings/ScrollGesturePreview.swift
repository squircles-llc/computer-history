import AppKit

/// The two parts of the demonstration share a display clock. Each swipe brings earlier
/// moments to the middle. Lifting the fingers lets the strip coast a little farther.
final class ScrollGesturePreview: NSView {
    struct Step: Equatable {
        static let duration = 5.0
        var held: CGFloat
        var contact: CGFloat
        var position: CGFloat
        var blur: CGFloat
        var secondsBack: Double
        var overlay: CGFloat

        /// Reduce Motion shows where to move and the open timeline together.
        static let still = Step(held: 1, contact: 1, position: 0.3, blur: 0, secondsBack: 30, overlay: 1)

        static func at(_ elapsed: Double) -> Step {
            let time = elapsed.truncatingRemainder(dividingBy: duration)
            func ramp(_ start: Double, _ length: Double) -> Double {
                let t = min(1, max(0, (time - start) / length))
                return t * t * (3 - 2 * t)
            }
            let swipe = time < 1.85 ? 0.55 : 2.05
            let position = ramp(swipe, 0.66)
            let distance = ramp(0.55, 0.88) + ramp(2.05, 0.88)
            return Step(
                held: ramp(0.08, 0.22) - ramp(3.05, 0.28),
                contact: ramp(swipe - 0.18, 0.18) - ramp(swipe + 0.6, 0.2),
                position: position, blur: position - ramp(swipe + 0.1, 0.66),
                secondsBack: 15 * distance, overlay: ramp(0.55, 0.2) - ramp(4.1, 0.33)
            )
        }
    }

    private let motion: Motion
    private let fingers = Trackpad()
    private let screen: PreviewTimeline
    private var link: CADisplayLink?
    private var start: CFTimeInterval?
    private var displayOptions: (any NSObjectProtocol)?

    init(apps: AppCatalog, motion: Motion) {
        self.motion = motion
        screen = PreviewTimeline(apps: apps, motion: motion)
        super.init(frame: .zero)
        for view in [fingers, screen] {
            view.wantsLayer = true
            view.layer?.cornerRadius = 10
            view.layer?.cornerCurve = .continuous
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 202),
            fingers.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            fingers.widthAnchor.constraint(equalToConstant: 150),
            fingers.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            fingers.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            screen.leadingAnchor.constraint(equalTo: fingers.trailingAnchor, constant: 8),
            screen.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            screen.topAnchor.constraint(equalTo: fingers.topAnchor), screen.bottomAnchor.constraint(equalTo: fingers.bottomAnchor),
        ])
        show(.still, jumping: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        if let displayOptions { NSWorkspace.shared.notificationCenter.removeObserver(displayOptions) }
        link?.invalidate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NSWorkspace.shared.notificationCenter
        if let displayOptions { center.removeObserver(displayOptions) }
        displayOptions = nil
        if window != nil {
            displayOptions = center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMotion() }
            }
        }
        updateMotion()
    }

    private func updateMotion() {
        link?.invalidate()
        link = nil
        start = nil
        guard window != nil, !motion.reducesMotion() else {
            show(.still, jumping: true)
            return
        }
        let link = displayLink(target: self, selector: #selector(advance))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// The pose the trackpad and timeline have in common.
    var step: Step { fingers.step }

    @objc private func advance(_ link: CADisplayLink) {
        let origin = start ?? link.targetTimestamp
        start = origin
        let step = Step.at(link.targetTimestamp - origin)
        show(step, jumping: step.overlay == 0 && step.secondsBack == 0)
    }

    private func show(_ step: Step, jumping: Bool) {
        if fingers.step != step { fingers.step = step }
        screen.show(secondsBack: step.secondsBack, opacity: step.overlay, jumping: jumping)
    }

    /// A diagram, in physical keyboard order. The trailing samples stretch with the
    /// distance traveled over the last tenth of a second and vanish at rest.
    private final class Trackpad: NSView {
        var step = Step.still { didSet { needsDisplay = true } }
        private let blue = NSColor(srgbRed: 0, green: 0.44, blue: 0.98, alpha: 1)
        private let keys = ["control", "option"].map {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 19, weight: .semibold))
        }

        override func draw(_ dirtyRect: NSRect) {
            // The system's fills and label colours, which AppKit resolves in the view's own
            // appearance while it draws, so the diagram stands on the plate in light and dark.
            let ink = NSColor.labelColor
            NSColor.quaternarySystemFill.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
            let pad = NSRect(x: 14, y: 22, width: bounds.width - 28, height: 84)
            let outline = NSBezierPath(roundedRect: pad, xRadius: 7, yRadius: 7)
            outline.lineWidth = 1.5
            NSColor.tertiaryLabelColor.setStroke()
            outline.stroke()

            for (index, key) in keys.enumerated() {
                let rect = NSRect(x: bounds.midX + (index == 0 ? -47 : 4), y: 123, width: 43, height: 40)
                let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
                (NSColor.systemFill.blended(withFraction: step.held, of: blue) ?? .systemFill).setFill()
                path.fill()
                if let key {
                    let color = ink.blended(withFraction: step.held, of: .white) ?? ink
                    let image = key.withSymbolConfiguration(.init(hierarchicalColor: color)) ?? key
                    image.draw(at: NSPoint(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
                }
            }
            let travel = pad.width - 66
            let x = pad.minX + 33 + step.position * travel
            for offset: CGFloat in [-12, 12] {
                let dot = NSRect(x: x + offset - 9, y: pad.midY + offset / 4 - 9, width: 18, height: 18)
                if step.blur > 0 {
                    for i in 1...12 {
                        let t = CGFloat(i) / 13
                        blue.withAlphaComponent(0.12 * (1 - t) * step.contact).setFill()
                        NSBezierPath(ovalIn: dot.offsetBy(dx: -travel * step.blur * t, dy: 0)).fill()
                    }
                }
                blue.withAlphaComponent(step.contact).setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            if step == .still {
                let arrow = NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 17, weight: .medium).applying(.init(hierarchicalColor: blue)))
                arrow?.draw(at: NSPoint(x: pad.maxX - 38, y: pad.midY - 10), from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
    }
}
