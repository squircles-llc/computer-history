import AppKit
import QuartzCore

/// Dashed lines shown while the search panel is dragged, marking its home position, which
/// it snaps to: vertical lines where the panel's sides are when it is centered, and a
/// horizontal line at the default height of its top edge. They run across the screen.
///
/// The lines fade in and out with the drag, and brighten gradually while the panel sits
/// on them.
final class SearchPanelGuideView: NSView {
    /// The panel's frame at its home position, in this view's coordinates. The lines
    /// continue its left, right and top edges.
    var homeFrame = NSRect.zero { didSet { needsLayout = true } }
    /// The lines the panel is snapped to at the moment, which are drawn stronger.
    var snappedAxes: Set<NSEvent.GestureAxis> = [] { didSet { updateColors() } }

    private static let fadeDuration: TimeInterval = 0.25
    /// Slow in and slow out, so a line changing strength does not flick.
    private static let colorChangeDuration: CFTimeInterval = 0.35

    /// The lines at the home frame's sides, which mark the horizontal position.
    private let sideLines = [CAShapeLayer(), CAShapeLayer()]
    /// The line at the home frame's top edge, which marks the vertical position.
    private let topLine = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for line in sideLines + [topLine] {
            line.fillColor = nil
            line.lineWidth = 1
            line.lineDashPattern = [6, 5]
            // A soft dark edge keeps the light line visible on any recorded frame.
            line.shadowColor = .black
            line.shadowOpacity = 0.2
            line.shadowRadius = 1
            line.shadowOffset = .zero
            layer?.addSublayer(line)
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // The lines are only a picture; everything under them stays reachable.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Adds the view to `superview` under `sibling` and fades it in.
    func fadeIn(in superview: NSView, below sibling: NSView) {
        frame = superview.bounds
        autoresizingMask = [.width, .height]
        alphaValue = 0
        superview.addSubview(self, positioned: .below, relativeTo: sibling)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = 1
        }
    }

    /// Fades the view out and removes it.
    func fadeOut() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = 0
        } completionHandler: { [self] in
            MainActor.assumeIsolated { removeFromSuperview() }
        }
    }

    override func layout() {
        super.layout()
        func line(from start: CGPoint, to end: CGPoint) -> CGPath {
            let path = CGMutablePath()
            path.move(to: start)
            path.addLine(to: end)
            return path
        }
        // The lines follow the geometry at once; only their color is animated.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (layer, edge) in zip(sideLines, [homeFrame.minX, homeFrame.maxX]) {
            let x = edge.rounded() + 0.5
            layer.path = line(from: CGPoint(x: x, y: bounds.minY), to: CGPoint(x: x, y: bounds.maxY))
        }
        let y = homeFrame.maxY.rounded() + 0.5
        topLine.path = line(from: CGPoint(x: bounds.minX, y: y), to: CGPoint(x: bounds.maxX, y: y))
        CATransaction.commit()
    }

    private func updateColors() {
        func color(isSnapped: Bool) -> CGColor { NSColor.white.withAlphaComponent(isSnapped ? 0.6 : 0.25).cgColor }
        CATransaction.begin()
        CATransaction.setAnimationDuration(Self.colorChangeDuration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        for line in sideLines { line.strokeColor = color(isSnapped: snappedAxes.contains(.horizontal)) }
        topLine.strokeColor = color(isSnapped: snappedAxes.contains(.vertical))
        CATransaction.commit()
    }
}
