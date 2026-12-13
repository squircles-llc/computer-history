import AppKit
import os
import SwiftUI

/// The glass bars of the sessions laid out in the timeline: the system's clear glass, tinted
/// in each app's color, with one rounded bar for each session.
///
/// The bars are elements in a copy of the system's own glass layers (`GlassElementLayers`).
/// A bar that moves or changes its width is then a frame set on two layers, and several
/// hundred bars cost the main thread a millisecond or two at each step of a zoom. The public
/// ways to glass cost far more for bars this many: a glass view (`NSGlassEffectView`) for
/// each bar lays out a view graph of its own at every change of frame; a SwiftUI glass
/// effect for each bar is laid out again by SwiftUI; and one SwiftUI glass shape for each
/// tint has its outline worked out and drawn as a picture whenever a bar changes.
///
/// SwiftUI makes the layers. For the tints that are new it makes a template, one small
/// capsule of each in a glass container, in a hosting view that is never seen and is removed
/// once copied. The first copy becomes the glass; of a later one only the tint layers are
/// taken. So a new tint costs what its own template costs, whatever the number of tints
/// shown. When the appearance or an accessibility display option changes, the glass is made
/// again from new templates.
///
/// The layers are not public. When their classes are missing or SwiftUI arranges them in
/// another way, the bars are drawn as one SwiftUI glass shape for each tint
/// (`TimelineBarShapes`), which costs more at each change, and the log says why.
final class TimelineBarGlass: NSView {
    struct Bar: Equatable {
        /// What tells the bar from the others, the same for as long as it is shown.
        var id: TimelineLayout.Span.ID
        var tint: NSColor
        /// Where the bar begins and how wide it is, in the view's coordinates.
        var minX: CGFloat
        var width: CGFloat
    }

    /// The bars shown, as last asked for.
    private(set) var bars: [Bar] = []

    /// Whether the bars are elements of the system's glass layers, and not SwiftUI shapes.
    private(set) var usesElements: Bool

    /// Why no view draws its bars as elements any more, once one has found the system's
    /// layers not to be as expected.
    private static var elementFault: String?
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Timeline", category: "TimelineBarGlass")

    private let barHeight: CGFloat

    // The bars as elements.
    private var layers: GlassElementLayers?
    /// Whether the glass was made for an appearance that is no longer in force. It is
    /// shown until the glass for the new appearance holds every tint of the bars.
    private var isGlassOutdated = false
    /// The glass for the appearance in force while the glass shown is outdated.
    private var replacement: GlassElementLayers?
    /// The view whose layer holds the glass. Its layers are this class's own, where the
    /// layers of a view that AppKit backs are AppKit's.
    private let layerHost = NSView()
    private var elements: [TimelineLayout.Span.ID: Element] = [:]
    private var spareElements: [NSColor: [Element]] = [:]
    /// The template SwiftUI is making, and the tints it is for. A template given up or taken
    /// is removed, and with none the display link stops.
    private var template: (view: NSView, tints: [NSColor])? {
        didSet {
            if let old = oldValue?.view, old !== template?.view { old.removeFromSuperview() }
            if template == nil { stopTemplateLink() }
        }
    }
    private var templateLink: CADisplayLink?
    /// At how many refreshes of the display the template in work had no layers to copy.
    private var refreshesWithoutTemplate = 0
    /// SwiftUI gives a template its layers within a refresh or two of a visible window.
    private static let refreshesToWaitForTemplate = 120

    // The bars as SwiftUI shapes.
    private(set) var shapes: TimelineBarShapes?

    /// The tints the glass holds, in the order they came.
    var elementTints: [NSColor] { layers?.tints.map(\.color) ?? [] }
    /// The tints the render server draws, from the lowest layer up.
    var shownElementTints: [NSColor] { layers?.shownTints ?? [] }
    /// How many elements are shown: in the layer that shapes the glass, and in each tint's.
    var elementCounts: (shapes: Int, tints: [Int]) {
        func shown(_ holder: CALayer) -> Int { (holder.sublayers ?? []).count { !$0.isHidden } }
        return (layers.map { shown($0.shapes) } ?? 0, layers?.tints.map { shown($0.elements) } ?? [])
    }

    /// The two layers of a bar: the one that shapes the glass and the one that tints it.
    private struct Element {
        var shape: CALayer
        var tint: CALayer
        var color: NSColor
    }

    /// - Parameter usesElements: Whether to draw the bars as elements of the system's glass
    ///   layers. By default, whether this system has those layers as expected.
    init(barHeight: CGFloat, usesElements: Bool = GlassElementLayers.classes != nil && TimelineBarGlass.elementFault == nil) {
        self.barHeight = barHeight
        self.usesElements = usesElements
        super.init(frame: .zero)
        if usesElements {
            // SwiftUI's layers count from the top left.
            let holder = CALayer()
            holder.isGeometryFlipped = true
            layerHost.layer = holder
            layerHost.wantsLayer = true
            layerHost.autoresizingMask = [.width, .height]
            addSubview(layerHost)
            // An observer by selector is let go with the view.
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(accessibilityDisplayOptionsDidChange(_:)), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
            )
        } else {
            if GlassElementLayers.classes == nil { Self.recordFault("the glass's layer classes are missing") }
            showShapes()
        }
    }

    @objc private func accessibilityDisplayOptionsDidChange(_ notification: Notification) {
        makeGlassAgain()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // The bars are scenery.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeGlass()
        if shapes != nil { placeShapes() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A display link holds its view: it runs only while there is a template to take and
        // a window whose refreshes drive it.
        if window != nil, template != nil { startTemplateLink() } else { stopTemplateLink() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // The corner radii are whole device pixels.
        placeElements()
        if shapes != nil { placeShapes() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        makeGlassAgain()
    }

    /// Shows these bars and no others.
    func show(_ bars: [Bar]) {
        self.bars = bars
        guard usesElements else { return placeShapes() }
        makeTemplateIfNeeded()
        showReplacementIfReady()
        placeElements()
    }

    /// The same session is still in front. Its two layers alone need to grow.
    func extendLastBar(to width: CGFloat) {
        guard let index = bars.indices.last, bars[index].width != width else { return }
        bars[index].width = width
        guard usesElements else { return placeShapes() }
        let bar = bars[index]
        guard let element = elements[bar.id] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place(element, for: bar)
        CATransaction.commit()
    }

    // MARK: Elements

    private func place(_ element: Element, for bar: Bar) {
        // The glass's layers count from the top left.
        let y = ((bounds.height - barHeight) / 2).rounded()
        let frame = CGRect(x: bar.minX, y: y, width: bar.width, height: barHeight)
        let radius = TimelineBarShapes.cornerRadius(of: frame, pixelsPerPoint: pixelsPerPoint)
        guard element.shape.frame != frame || element.shape.cornerRadius != radius else { return }
        for layer in [element.shape, element.tint] {
            layer.frame = frame
            layer.cornerRadius = radius
        }
    }

    /// Gives every bar whose tint the glass holds its two elements, at the bar's place.
    private func placeElements() {
        guard let layers else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // An element whose bar is gone, or has another tint now, is put aside first, so
        // that no bar shows in a tint it no longer has while the glass of its new tint is
        // being made.
        let tints = Dictionary(bars.lazy.map { ($0.id, $0.tint) }) { first, _ in first }
        for (id, element) in elements where tints[id] != element.color {
            element.shape.isHidden = true
            element.tint.isHidden = true
            spareElements[element.color, default: []].append(element)
            elements[id] = nil
        }
        var holders: [NSColor: CALayer] = [:]
        for tint in layers.tints { holders[tint.color] = tint.elements }
        for bar in bars {
            guard let holder = holders[bar.tint] else { continue }
            var element = elements[bar.id]
            if element == nil {
                if let spare = spareElements[bar.tint]?.popLast() {
                    spare.shape.isHidden = false
                    spare.tint.isHidden = false
                    element = spare
                } else {
                    let made = Element(shape: layers.makeElement(), tint: layers.makeElement(), color: bar.tint)
                    layers.shapes.addSublayer(made.shape)
                    holder.addSublayer(made.tint)
                    element = made
                }
                elements[bar.id] = element
            }
            if let element { place(element, for: bar) }
        }
        // The tints from the lowest layer up, in the order the bars first show them, as
        // SwiftUI stacks one shape for each tint: the same bars give the same picture
        // whatever was shown before.
        var order: [NSColor] = []
        var seen: Set<NSColor> = []
        for bar in bars where seen.insert(bar.tint).inserted { order.append(bar.tint) }
        layers.show(tints: order)
    }

    private var pixelsPerPoint: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    /// Stretches the glass over the row of the bars, as wide as the view.
    private func placeGlass() {
        guard let layers else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers.place(in: bounds, row: CGRect(x: 0, y: ((bounds.height - barHeight) / 2).rounded(), width: bounds.width, height: barHeight))
        CATransaction.commit()
    }

    // MARK: Templates

    /// Has SwiftUI make the glass of the tints that the bars have and the glass does not,
    /// unless it is making it already.
    private func makeTemplateIfNeeded() {
        var missing: [NSColor] = []
        let held = (isGlassOutdated ? replacement : layers)?.tints.map(\.color) ?? []
        for bar in bars where !missing.contains(bar.tint) && !held.contains(bar.tint) {
            missing.append(bar.tint)
        }
        // A template in work is let finish, so that tints that keep coming cannot keep the
        // glass from being made; the tints it lacks get the next one.
        guard !missing.isEmpty, template == nil else { return }
        let view = NSHostingView(rootView: Template(tints: missing, height: barHeight))
        view.sizingOptions = []
        view.frame = NSRect(origin: .zero, size: Template.size(tints: missing.count, height: barHeight))
        // The template is laid out and has its layers, and none of it is drawn.
        view.alphaValue = 0
        addSubview(view)
        template = (view, missing)
        refreshesWithoutTemplate = 0
        startTemplateLink()
    }

    /// The glass's values are for one appearance: has the glass made again for the bars
    /// shown.
    private func makeGlassAgain() {
        guard usesElements else { return }
        isGlassOutdated = layers != nil
        replacement = nil
        template = nil
        makeTemplateIfNeeded()
    }

    /// Shows the glass made for the appearance in force once it holds every tint of the
    /// bars, so that no bar goes without glass meanwhile.
    private func showReplacementIfReady() {
        guard isGlassOutdated, let replacement else { return }
        let held = replacement.tints.map(\.color)
        guard bars.allSatisfy({ held.contains($0.tint) }) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers?.root.removeFromSuperlayer()
        elements = [:]
        spareElements = [:]
        layerHost.layer?.addSublayer(replacement.root)
        layers = replacement
        isGlassOutdated = false
        self.replacement = nil
        CATransaction.commit()
        placeGlass()
    }

    /// SwiftUI gives a template's layers their places after the turn of the run loop in
    /// which it makes them, so the copy is taken at the next refresh of the display at which
    /// they have them: the bars of a new tint are drawn a refresh or two after the others.
    private func startTemplateLink() {
        guard templateLink == nil, window != nil else { return }
        let link = displayLink(target: self, selector: #selector(templateLinkDidFire(_:)))
        link.add(to: .main, forMode: .common)
        templateLink = link
    }

    private func stopTemplateLink() {
        templateLink?.invalidate()
        templateLink = nil
    }

    @objc private func templateLinkDidFire(_ link: CADisplayLink) {
        if !takeTemplate(), template != nil, window?.isVisible == true {
            refreshesWithoutTemplate += 1
            if refreshesWithoutTemplate > Self.refreshesToWaitForTemplate { useShapes(because: "SwiftUI made no glass layers for a template") }
        }
    }

    /// Returns once the glass holds every tint of the bars shown, or the bars are SwiftUI
    /// shapes: what the overlay waits for before it is ordered in, when no display drives
    /// the display link. SwiftUI makes a template's layers in a window off screen as well,
    /// within a turn or two of the run loop. If it has not after as many turns as the
    /// display link waits refreshes, the bars are drawn as SwiftUI shapes from then on.
    func glassMade() async {
        var turns = 0
        while usesElements, template != nil, turns <= Self.refreshesToWaitForTemplate {
            if takeTemplate() { continue }
            turns += 1
            await withCheckedContinuation { (turn: CheckedContinuation<Void, Never>) in
                RunLoop.main.perform { turn.resume() }
            }
        }
        // SwiftUI makes a template's layers in a window off screen within a turn or two:
        // none after so many is a fault, and the overlay comes with the bars as shapes.
        if usesElements, template != nil { useShapes(because: "SwiftUI made no glass layers for a template") }
    }

    /// Takes the copy of the template in work, if SwiftUI has made its layers and given
    /// them their places. Returns whether it did.
    @discardableResult
    func takeTemplate() -> Bool {
        guard let template else { return false }
        template.view.layoutSubtreeIfNeeded()
        template.view.layer?.layoutIfNeeded()
        guard let layer = template.view.layer, let glass = GlassElementLayers.glassLayer(in: layer) else { return false }
        let copy: GlassElementLayers
        do {
            copy = try GlassElementLayers(copying: glass, tints: template.tints)
        } catch {
            useShapes(because: error.description)
            return true
        }
        // The template has given what it was made for.
        self.template = nil
        if layers == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layerHost.layer?.addSublayer(copy.root)
            layers = copy
            CATransaction.commit()
            placeGlass()
        } else if isGlassOutdated {
            if replacement == nil { replacement = copy } else { replacement?.adoptTints(of: copy) }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layers?.adoptTints(of: copy)
            CATransaction.commit()
            placeGlass()
        }
        // The bars may have tints by now that this template did not hold.
        makeTemplateIfNeeded()
        showReplacementIfReady()
        placeElements()
        return true
    }

    // MARK: Shapes

    /// Draws the bars as SwiftUI shapes from now on, in this view and in every view made
    /// after it.
    private func useShapes(because reason: String) {
        Self.recordFault(reason)
        usesElements = false
        template = nil
        replacement = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        layers?.root.removeFromSuperlayer()
        layers = nil
        elements = [:]
        spareElements = [:]
        layerHost.removeFromSuperview()
        showShapes()
    }

    private func showShapes() {
        let shapes = TimelineBarShapes()
        let host = NSHostingView(rootView: TimelineBarShapesView(model: shapes))
        host.sizingOptions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        self.shapes = shapes
        placeShapes()
    }

    private func placeShapes() {
        guard let shapes else { return }
        // SwiftUI's coordinates count from the top left.
        let y = ((bounds.height - barHeight) / 2).rounded()
        var made: [TimelineBarShapes.Shape] = []
        var indexes: [NSColor: Int] = [:]
        for bar in bars {
            let rect = CGRect(x: bar.minX, y: y, width: bar.width, height: barHeight)
            if let index = indexes[bar.tint] {
                made[index].bars.append(rect)
            } else {
                indexes[bar.tint] = made.count
                made.append(.init(id: made.count, tint: bar.tint, bars: [rect]))
            }
        }
        if shapes.shapes != made { shapes.shapes = made }
    }

    /// Keeps the first reason the system's layers were not as expected, and logs it once.
    private static func recordFault(_ reason: String) {
        guard elementFault == nil else { return }
        elementFault = reason
        logger.fault("The timeline's bars are drawn as SwiftUI shapes, which is slower: \(reason, privacy: .public)")
    }

    /// One capsule of clear glass in each tint, side by side in one glass container.
    private struct Template: View {
        var tints: [NSColor]
        var height: CGFloat

        private static let width: CGFloat = 16
        private static let spacing: CGFloat = 4
        /// Where the first capsule stands. It is not the view's origin, so that a layer
        /// that counts from the glass's origin can be told from one that counts from zero.
        private static let origin = CGPoint(x: 8, y: 4)

        static func size(tints: Int, height: CGFloat) -> CGSize {
            CGSize(width: origin.x + CGFloat(tints) * (width + spacing), height: origin.y + height)
        }

        var body: some View {
            // The shapes are rendered together, and with no spacing none flows into another.
            GlassEffectContainer(spacing: 0) {
                HStack(spacing: Self.spacing) {
                    ForEach(Array(tints.enumerated()), id: \.offset) { _, tint in
                        // Clear glass carries a tint at full strength, where regular glass grays it.
                        Color.clear.frame(width: Self.width, height: height)
                            .glassEffect(.clear.tint(Color(nsColor: tint)), in: Capsule())
                    }
                }
                .padding(.leading, Self.origin.x)
                .padding(.top, Self.origin.y)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            // The capsules stand where the copy looks for them in every language.
            .environment(\.layoutDirection, .leftToRight)
        }
    }
}
