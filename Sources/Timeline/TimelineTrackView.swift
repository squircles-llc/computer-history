import AppKit

/// The visible part of the timeline: one rounded bar of tinted glass per app session,
/// the app icons and the tick scale, on which the moments at markers stand out in the accent colour.
/// There is no separate playhead: the moment shown is the one in the middle of the
/// view, and the tick of the scale nearest to it, the playhead tick, stands tall.
///
/// The view is as large as the visible area and shows whatever lies at the scroll position
/// of the timeline's scroll view: `x = leadingInset + offset × pointsPerSecond − scrollX` (less `displayShift` during a glide).
/// The moment shown is the one at the scroll position, in the middle of the view; while the
/// drawing glides after a jump it is already the moment arrived at, and its tick, drawn tall,
/// glides in with everything else.
/// The scrolled content itself is an empty view of the timeline's full length, which can
/// be weeks at many points per second, far more than a view can hold as a drawing.
///
/// What is shown is laid out once for a stretch of the timeline a little longer than the
/// view (`content`): the scale as a picture, the bars as elements of the system's glass
/// (`TimelineBarGlass`), the icons as image views. A change of the scroll position then
/// only moves that stretch, by any part of a point, as one translation of the content's
/// layers. AppKit is not told of it, because a view that moves in its window lays out
/// again all the glass it holds. Nothing is drawn or laid out again until the view comes to the stretch's end,
/// or the scale, the zoom or the recordings change. A glide's whole way is laid out before it
/// starts, so that it is one translation from its first frame to its last. Only what depends
/// on the moment shown follows the scroll position: the tall tick and the ticks settling
/// behind it, a small picture of their own made again when the moment comes to another tick;
/// and the icon of a bar that reaches beyond the view stays at the view's edge.
final class TimelineTrackView: NSView {
    var layout = TimelineLayout() {
        didSet {
            guard isContentValid, layout.extendedFrom == oldValue.end else { return invalidateContent() }
            // A growing end outside the laid-out stretch leaves the picture as it is.
            guard !layout.isEmpty, contentX(for: oldValue.duration) <= content.frame.width + Self.barOverhang else { return }
            revealScale()
            // The newest marker may move onto a tick that was beyond the end.
            if let last = markerOffsets.last, last + (scale.momentTickStep ?? 0) >= oldValue.duration {
                let date = layout.clockDate(at: last)
                if scale.momentTick(for: date, on: oldValue) != scale.momentTick(for: date, on: layout) {
                    scaleView.needsDisplay = true
                    raisedView.needsDisplay = true
                }
            }
            if layout.screenGaps.last?.upperBound != layout.duration { extendLastBar() }
        }
    }
    var pointsPerSecond: CGFloat = 8 { didSet { invalidateContent() } }
    /// Empty space before the first and after the last moment, so that either end can be
    /// scrolled under the playhead in the middle of the visible area.
    var leadingInset: CGFloat = 0 { didSet { invalidateContent() } }
    /// How far the timeline is scrolled, in points. The moment shown is the one there.
    private(set) var scrollX: CGFloat = 0
    /// How far what is drawn lags behind the scroll position while the drawing glides after
    /// a jump: what is drawn is what lies at `scrollX + displayShift`.
    private(set) var displayShift: CGFloat = 0
    /// The farthest a glide travels, in view widths. A jump from farther glides only this
    /// last part of the way: all of a glide's way is laid out before it starts, and a way
    /// longer than a view passes by too fast to be followed anyway.
    static let longestGlide: CGFloat = 1
    /// The width of the whole timeline with the insets at both ends.
    var contentWidth: CGFloat { leadingInset * 2 + CGFloat(layout.duration) * pointsPerSecond }
    /// Called while the user drags the timeline, with the scroll position to move to.
    var onDrag: ((CGFloat) -> Void)?
    /// Called when the user presses the timeline, before a drag or a click comes of it.
    var onPress: (() -> Void)?
    /// Called when the user lets go of the timeline, after a drag and after a click.
    var onRelease: (() -> Void)?
    /// Offsets of the markers in order. The tick of the scale that stands for a marker's moment is
    /// in the marker's colour.
    var markerOffsets: [TimeInterval] = [] {
        didSet {
            scaleView.needsDisplay = true
            raisedView.needsDisplay = true
        }
    }
    /// Called with the offset the user clicked.
    var onSelectOffset: ((TimeInterval) -> Void)?

    private static let barHeight: CGFloat = 8
    static let iconSize: CGFloat = 22
    static let dragThreshold: CGFloat = 3
    private static let tickWidth: CGFloat = 1.5
    private static let minorTickHeight: CGFloat = 4
    private static let majorTickHeight: CGFloat = 11
    /// The tick nearest the middle of the view, the playhead tick, stands for the moment shown: it is wider than
    /// the others and nearly as tall as the view.
    private static let currentTickWidth: CGFloat = 2.5
    private static let currentTickTopInset: CGFloat = 5
    /// How far beyond the view a bar that goes on is laid out, so that its round end is
    /// out of sight.
    private static let barOverhang: CGFloat = 20
    /// The raised ticks the playhead leaves behind as it moves (see `TimelineTickWake`).
    private var wake = TimelineTickWake()
    /// Redraws the raised ticks while they settle.
    private(set) var wakeLink: CADisplayLink?
    /// Where a press began and how far the timeline was scrolled then.
    private var dragOrigin: (pointerX: CGFloat, scrollX: CGFloat)?
    private var isDragging = false

    /// A view that shows a picture the track draws: all of it, also the part out of sight,
    /// and again only when the track says so. (A view that AppKit draws is drawn only where
    /// AppKit takes it to be in sight, and again whenever more of it comes into sight.)
    ///
    /// The picture is drawn into a surface that the render server reads as it is. (An image
    /// made from a bitmap context is copied and converted when the layer tree is committed,
    /// which took twice as long as drawing it.)
    private final class PictureView: NSView {
        var drawContent: (() -> Void)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            let scale = window?.backingScaleFactor ?? 1
            let width = Int((bounds.width * scale).rounded(.up)), height = Int((bounds.height * scale).rounded(.up))
            guard width > 0, height > 0, let surface = IOSurface(properties: [
                .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
            ]) else {
                layer?.contents = nil
                return
            }
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space.copyPropertyList() ?? "" as CFString)
            guard surface.lock(seed: nil) == kIOReturnSuccess else {
                layer?.contents = nil
                return
            }
            let context = CGContext(
                data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )
            if let context {
                context.clear(CGRect(x: 0, y: 0, width: width, height: height))
                context.scaleBy(x: scale, y: scale)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                effectiveAppearance.performAsCurrentDrawingAppearance { drawContent?() }
                NSGraphicsContext.restoreGraphicsState()
            }
            // Only a surface that was drawn is shown.
            let unlocked = surface.unlock(seed: nil) == kIOReturnSuccess
            layer?.contents = context != nil && unlocked ? surface : nil
        }

        // Drawn into a context that is not the view's layer, as for a picture of the view.
        override func draw(_ dirtyRect: NSRect) { drawContent?() }
    }

    /// One app session laid out: where its bar goes and, if the bar is long enough, its icon.
    private struct Bar {
        var span: TimelineLayout.Span
        /// Where the session begins and ends in the content, cut to the ticks at the edges of pauses.
        var startX: CGFloat
        var endX: CGFloat
        var hasIcon: Bool
    }

    /// The stretch of the timeline laid out, which moves under the view as the timeline scrolls.
    private let content = NSView()
    /// Where the content begins, as a scroll position: what lies at `contentOrigin` is
    /// at the content's left edge.
    private var contentOrigin: CGFloat = 0
    /// How far the content reaches beyond the view on either side when it is laid out.
    private var contentMargin: CGFloat = 0
    /// Whether the content shows the timeline as it is now, at its zoom.
    private var isContentValid = false
    /// The scale's ticks, each at its own height.
    private let scaleView = PictureView()
    /// The scale is drawn through the end of the content. Only the part up to Now shows.
    private let scaleClip = NSView()
    /// The playhead tick, and the ticks settling behind it.
    private let raisedView = PictureView()
    /// The tick the raised view shows as the playhead tick.
    private var shownPlayheadTick: Date?
    /// The moments the raised view covers.
    private var raisedMoments: ClosedRange<Date>?
    /// Until when ticks settle: `TimelineTickWake.duration` after the playhead tick last went from
    /// one tick to another.
    private var settlingEnd: TimeInterval = 0
    private let barView = TimelineBarGlass(barHeight: TimelineTrackView.barHeight)
    /// Where the bars' colors and the icons come from. The icons are the ones it has drawn
    /// away from the main thread: an icon of the system's own, given to an image view before
    /// the system has drawn it, has the view ask for a placeholder while it draws, and the
    /// system logs a fault for it.
    var catalog = AppCatalog.shared
    private var iconObserver: (any NSObjectProtocol)?
    private let iconHolder = NSView()
    /// The sessions laid out, in order.
    private var bars: [Bar] = []
    /// The icons in use, by the session each stands for, with the app each shows.
    private var iconViews: [TimelineLayout.Span.ID: (view: NSImageView, bundleID: String)] = [:]
    private var spareIconViews: [NSImageView] = []
    /// Whether the ticks the playhead passes settle behind it or are put down at once.
    private let motion: Motion

    /// - Parameter motion: Whether the ticks passed settle, or with Reduce Motion are put down at once.
    init(frame frameRect: NSRect = .zero, motion: Motion) {
        self.motion = motion
        super.init(frame: frameRect)
        scaleView.drawContent = { [weak self] in self?.drawScale() }
        raisedView.drawContent = { [weak self] in self?.drawRaisedTicks() }
        // The ticks pass behind the glass bars, and the icons stand on them.
        scaleClip.clipsToBounds = true
        scaleClip.addSubview(scaleView)
        for subview in [scaleClip, raisedView, barView, iconHolder] { content.addSubview(subview) }
        content.wantsLayer = true
        addSubview(content)
        iconObserver = NotificationCenter.default.addObserver(forName: AppCatalog.didDrawIconNotification, object: nil, queue: nil) {
            [weak self] notification in
            guard let bundleID = notification.userInfo?[AppCatalog.bundleIDKey] as? String,
                  let style = notification.userInfo?[AppCatalog.styleKey] as? AppCatalog.IconStyle else { return }
            let catalog = (notification.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { self?.iconDrawn(for: bundleID, style: style, by: catalog) }
        }
    }

    isolated deinit {
        if let iconObserver { NotificationCenter.default.removeObserver(iconObserver) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// How the scroll position comes to a new place.
    enum Move {
        /// Through everything on the way: the ticks it passes leave their trail.
        case continuous
        /// The present moved. No ticks were passed by a gesture or playback.
        case clock
        /// At once: nothing on the way is passed, and no tick is raised for it.
        case jump
        /// At once, as `jump`, while the drawing stays where it is, or at most
        /// `longestGlide` from the new place, and glides there as `displayShift` is brought to zero.
        case jumpLeavingDrawing
    }

    /// Scrolls the timeline to a position, in points.
    func scroll(to x: CGFloat, _ move: Move) {
        switch move {
        case .continuous:
            break
        case .clock:
            scrollX = x
            // Keep the exact time in the scroll view. At a coarse zoom the drawing
            // can stay put until the changes since the last translation add to a pixel.
            if isContentValid, let layer = content.layer,
               abs(contentMargin - visibleMinX - layer.sublayerTransform.m41) < pixel {
                if scale.momentTick(for: middle, on: layout) != shownPlayheadTick { showRaisedTicks() }
                return
            }
            wake.reset()
            shownPlayheadTick = nil
        case .jump:
            endWake()
        case .jumpLeavingDrawing:
            endWake()
            let reach = bounds.width * Self.longestGlide
            displayShift = min(max(scrollX + displayShift - x, -reach), reach)
        }
        scrollX = x
        placeContent()
    }

    /// Moves the drawing to `shift` behind the scroll position, for a glide.
    func setDisplayShift(_ shift: CGFloat) {
        displayShift = shift
        placeContent()
    }

    func offset(atX x: CGFloat) -> TimeInterval {
        TimeInterval((x + scrollX + displayShift - leadingInset) / pointsPerSecond)
    }

    /// The moment shown: the one at the scroll position. While the drawing glides, it lies
    /// where the drawing is heading, not in the middle of the drawing.
    private var middle: Date { layout.clockDate(at: TimeInterval(scrollX / pointsPerSecond)) }

    /// Where an offset lies in the content.
    private func contentX(for offset: TimeInterval) -> CGFloat {
        leadingInset + CGFloat(offset) * pointsPerSecond - contentOrigin
    }

    // The bars and icons are scenery; every press and drag is the track's own.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    // MARK: Content

    // The track draws nothing itself. It is asked to display when its content is to be
    // laid out again, which is then done once, however many things changed.
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layoutContentIfNeeded()
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        layoutContentIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // An offscreen display link cannot take the last step of a settling trail.
        if window == nil {
            wakeLink?.invalidate()
            wakeLink = nil
            endWake()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        invalidateContent()
    }

    private func invalidateContent() {
        isContentValid = false
        needsDisplay = true
    }

    /// Where the left edge of the view lies in the content.
    private var visibleMinX: CGFloat { scrollX + displayShift - contentOrigin }

    /// Whether the content holds all that the view shows at a scroll position.
    private func contentCovers(scrollX x: CGFloat) -> Bool {
        x - contentOrigin >= 0 && x - contentOrigin + bounds.width <= content.frame.width
    }

    /// Moves the content to where the timeline is drawn. When the view has come to the
    /// content's end, or the drawing is to glide to a place the content does not hold, the
    /// content is laid out again.
    private func placeContent() {
        guard isContentValid, contentCovers(scrollX: scrollX + displayShift), contentCovers(scrollX: scrollX) else { return invalidateContent() }
        // Only the layers move. The content's views stay where they were laid out.
        content.layer?.sublayerTransform = CATransform3DMakeTranslation(contentMargin - visibleMinX, 0, 0)
        placeIcons()
        followMiddle()
    }

    /// Lays the content out around the scroll position, if it does not show the timeline
    /// as it is: the scale is drawn again, and every session in it gets its bar and icon.
    func layoutContentIfNeeded() {
        guard !isContentValid else { return }
        layoutContent()
    }

    /// Lays the content out if needed and returns once its bars are drawn as they will be
    /// seen, for a window that is not yet on screen.
    func barsMade() async {
        // Recordings that come while the glass is made lay the content out again.
        repeat {
            layoutContentIfNeeded()
            await barView.glassMade()
            // The icons appear with their bars, unless the system is slow to give them: then
            // each appears once it is drawn.
            await catalog.iconsDrawn(for: iconViews.values.map(\.bundleID), style: iconStyle, within: Self.longestIconWait)
            showDrawnIcons()
        } while !isContentValid
    }

    /// How long the bars wait for their icons. Drawing the icons of a screen's apps takes
    /// about 50 ms in a new process and a few milliseconds after.
    static let longestIconWait: Duration = .milliseconds(250)

    /// The style of the icons as the track is shown now.
    private var iconStyle: AppCatalog.IconStyle { AppCatalog.IconStyle(points: Self.iconSize, in: self) }

    private func iconDrawn(for bundleID: String, style: AppCatalog.IconStyle, by drawer: ObjectIdentifier?) {
        guard drawer == ObjectIdentifier(catalog), style == iconStyle else { return }
        for icon in iconViews.values where icon.bundleID.lowercased() == bundleID.lowercased() {
            icon.view.image = catalog.drawnIcon(for: icon.bundleID, style: style)
        }
    }

    /// Gives each icon view its app's icon as drawn in the track's style now, and has the
    /// icons not yet drawn drawn first.
    private func showDrawnIcons() {
        let style = iconStyle
        var missing: [String] = []
        for icon in iconViews.values {
            icon.view.image = catalog.drawnIcon(for: icon.bundleID, style: style)
            if icon.view.image == nil { missing.append(icon.bundleID) }
        }
        if !missing.isEmpty { catalog.drawIcons(for: missing, style: style, first: true) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        showDrawnIcons()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        showDrawnIcons()
    }

    /// Lays the content out around the scroll position, and, while the drawing glides, around
    /// all of its way there.
    func layoutContent() {
        isContentValid = true
        // A quarter of the view on either side: far enough that the timeline scrolls a
        // while before the next layout, near enough that little is laid out unseen.
        contentMargin = (bounds.width / 4).rounded(.up)
        let way = (min(scrollX, scrollX + displayShift))...(max(scrollX, scrollX + displayShift))
        contentOrigin = way.lowerBound - contentMargin
        let width = (way.upperBound - way.lowerBound + bounds.width + 2 * contentMargin).rounded(.up)
        content.frame = NSRect(x: -contentMargin, y: 0, width: width, height: bounds.height)
        content.layer?.sublayerTransform = CATransform3DMakeTranslation(contentMargin - visibleMinX, 0, 0)
        for subview in [barView, iconHolder] { subview.frame = content.bounds }
        // The scale's picture is no taller than its tallest tick.
        scaleView.frame = NSRect(x: 0, y: 0, width: content.bounds.width, height: Self.majorTickHeight)
        revealScale()
        scaleView.needsDisplay = true
        layoutBars()
        placeIcons()
        followMiddle(redrawing: true)
    }

    private var pixel: CGFloat { 1 / (window?.backingScaleFactor ?? 1) }

    // MARK: Bars

    /// A new frame or a growing gap does not move any earlier bars. When the same
    /// session continues, extend only its bar, adding its icon when it first fits.
    private func extendLastBar() {
        guard let span = layout.spans.last, let index = bars.indices.last, bars[index].span.id == span.id else {
            // A very short recording can start beyond the tick it will reach.
            return invalidateContent()
        }
        let endX = contentX(for: layout.duration)
        guard endX - bars[index].endX >= pixel else { return }
        bars[index].span = span
        bars[index].endX = endX
        if !bars[index].hasIcon, showsIcon(for: span) {
            bars[index].hasIcon = true
            addIcon(for: span)
        }
        barView.extendLastBar(to: rect(of: bars[index], from: 0, to: content.frame.width).width)
        placeIcon(for: bars[index])
    }

    private func showsIcon(for span: TimelineLayout.Span) -> Bool {
        CGFloat(span.duration) * pointsPerSecond >= Self.iconSize + 10
    }

    /// The sessions in the content.
    private func barsInContent() -> [Bar] {
        let range = TimeInterval((contentOrigin - leadingInset) / pointsPerSecond)...TimeInterval((contentOrigin + content.frame.width - leadingInset) / pointsPerSecond)
        // Recording between two pauses is drawn from tick to tick: from the tick that
        // stands for the moment it began to the one that stands for the moment it
        // stopped. Those are the playhead ticks when the timeline
        // rests at either edge of a pause, so the playhead tick stands at the end of the bars,
        // not inside or beside them. A bar at such an edge is stretched or cut to the
        // tick, and bars that lie wholly beyond it are left out.
        let scale = TimelineScale(pointsPerSecond: Double(pointsPerSecond))
        let reach = (scale.momentTickStep ?? 0) / 2
        func tickX(at offset: TimeInterval) -> CGFloat {
            let date = layout.clockDate(at: offset)
            return contentX(for: (scale.momentTick(for: date, on: layout) ?? date).timeIntervalSince(layout.start))
        }
        // Only edges near the content can change anything in it.
        let pauses = layout.screenGaps.filter { $0.lowerBound <= range.upperBound + reach && $0.upperBound >= range.lowerBound - reach }
        // The sessions are in order and do not overlap, so those in the content are one run.
        let spans = layout.spans
        let first = Self.partitionPoint(of: spans) { $0.offset + $0.duration < range.lowerBound - reach }
        let end = Self.partitionPoint(of: spans) { $0.offset <= range.upperBound + reach }
        return spans[first..<max(first, end)].compactMap { span -> Bar? in
            let end = span.offset + span.duration
            let before = pauses.last { $0.upperBound <= span.offset + 0.001 }
            let after = pauses.first { $0.lowerBound >= end - 0.001 }
            let low = before.map { tickX(at: $0.upperBound) } ?? -.infinity
            let high = after.map { tickX(at: $0.lowerBound) } ?? .infinity
            // Of spans that begin together, only the first begins the recording.
            let isFirst = span.ordinal == 0 && before.map { span.offset - $0.upperBound < 0.001 } ?? false
            let isLast = after.map { $0.lowerBound - end < 0.001 } ?? false
            let startX = isFirst ? low : min(max(contentX(for: span.offset), low), high)
            let endX = isLast ? high : min(max(contentX(for: end), low), high)
            // Recording shorter than the ticks are apart can begin and end on one
            // tick. Its first bar stays, as small as a bar gets.
            // The first recording can also be a single moment, with no preceding pause.
            let beginsTimeline = span.ordinal == 0 && span.offset == 0
            guard endX > startX || ((isFirst || beginsTimeline) && startX == high) else { return nil }
            return Bar(span: span, startX: startX, endX: endX, hasIcon: showsIcon(for: span))
        }
    }

    /// The index of the first element for which `isBefore` does not hold, in elements of
    /// which it holds for a prefix.
    private static func partitionPoint<Element>(of elements: [Element], where isBefore: (Element) -> Bool) -> Int {
        var low = 0
        var high = elements.count
        while low < high {
            let middle = (low + high) / 2
            if isBefore(elements[middle]) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The part of a bar between two edges, each `barOverhang` beyond the stretch it is
    /// laid out for. A one-point inset on each side leaves a visible gap between neighbors.
    private func rect(of bar: Bar, from low: CGFloat, to high: CGFloat) -> NSRect {
        let minX = max(bar.startX, low - Self.barOverhang)
        let maxX = min(bar.endX, high + Self.barOverhang)
        return NSRect(x: minX + 1, y: bounds.midY - Self.barHeight / 2, width: max(maxX - minX - 2, 2), height: Self.barHeight)
    }

    /// Gives every session in the content a glass bar in its app's color and, where the
    /// bar is long enough, an icon. A session keeps its icon view for as long as it is in
    /// the content.
    private func layoutBars() {
        bars = barsInContent()
        barView.show(bars.map { bar in
            let rect = rect(of: bar, from: 0, to: content.frame.width)
            return TimelineBarGlass.Bar(id: bar.span.id, tint: catalog.color(for: bar.span.bundleID), minX: rect.minX, width: rect.width)
        })
        // A span's identity is its place in the layout, which recordings loaded before it
        // move: an icon whose session is gone or is of another app now is put aside.
        let withIcons = Dictionary(bars.lazy.filter(\.hasIcon).map { ($0.span.id, $0.span.bundleID) }) { first, _ in first }
        for (id, icon) in iconViews where withIcons[id] != icon.bundleID {
            icon.view.isHidden = true
            spareIconViews.append(icon.view)
            iconViews[id] = nil
        }
        for bar in bars {
            guard bar.hasIcon, iconViews[bar.span.id] == nil else { continue }
            addIcon(for: bar.span)
        }
        let style = iconStyle
        // The content reaches a quarter of the view beyond it on either side, so the icons of
        // the sessions there are drawn before they scroll into view; in the other
        // appearance too, which the controls take from the brightness under them.
        let ahead = bars.map(\.span.bundleID)
        catalog.drawIcons(for: ahead, style: style)
        catalog.drawIcons(for: ahead, style: AppCatalog.IconStyle(
            points: style.points, scale: style.scale, appearance: style.appearance == .darkAqua ? .aqua : .darkAqua
        ))
    }

    /// Shows the icon of a span's app once the catalog has drawn it; an icon not yet drawn
    /// is drawn before the others waiting, and shown when it is.
    private func addIcon(for span: TimelineLayout.Span) {
        let view = spareIconViews.popLast() ?? makeIconView()
        iconViews[span.id] = (view, span.bundleID)
        let style = iconStyle
        view.image = catalog.drawnIcon(for: span.bundleID, style: style)
        view.isHidden = false
        if view.image == nil { catalog.drawIcons(for: [span.bundleID], style: style, first: true) }
    }

    private func makeIconView() -> NSImageView {
        let view = NSImageView(frame: NSRect(x: 0, y: 0, width: Self.iconSize, height: Self.iconSize))
        view.imageScaling = .scaleProportionallyUpOrDown
        iconHolder.addSubview(view)
        return view
    }

    /// Puts each icon in the middle of its session, or, for a session that reaches
    /// beyond the view, as near to it as the part of its bar in view allows. That part
    /// changes with the scroll position, so this follows it.
    private func placeIcons() {
        for bar in bars where bar.hasIcon { placeIcon(for: bar) }
    }

    private func placeIcon(for bar: Bar) {
        let visible = visibleMinX
        guard let view = iconViews[bar.span.id]?.view else { return }
        let part = rect(of: bar, from: visible, to: visible + bounds.width)
        let centerX = min(
            max(contentX(for: bar.span.offset + bar.span.duration / 2), part.minX + Self.iconSize / 2 + 2),
            part.maxX - Self.iconSize / 2 - 2
        )
        let origin = NSPoint(x: centerX - Self.iconSize / 2, y: bounds.midY - Self.iconSize / 2)
        if view.frame.origin != origin { view.setFrameOrigin(origin) }
    }

    // MARK: Scale

    private var scale: TimelineScale { TimelineScale(pointsPerSecond: Double(pointsPerSecond)) }

    /// The ticks in the marker's colour. A marker has no tick of its own: the regular tick
    /// that stands for its moment has its colour, also while it is the playhead tick or
    /// settling from it.
    var markerTicks: Set<Date> {
        let scale = scale
        return Set(markerOffsets.compactMap { scale.momentTick(for: layout.clockDate(at: $0), on: layout) })
    }

    private static func height(of tick: TimelineScale.Tick) -> CGFloat {
        minorTickHeight + (majorTickHeight - minorTickHeight) * CGFloat(tick.prominence)
    }

    private static func opacity(of tick: TimelineScale.Tick) -> Double {
        (0.2 + 0.3 * tick.prominence) * tick.opacity
    }

    /// Reveal complete ticks as the clock advances without drawing the scale again.
    private func revealScale() {
        let edge = scale.lastTick(through: layout.end).map { contentX(for: $0.timeIntervalSince(layout.start)) + Self.tickWidth } ?? 0
        let width = layout.isEmpty ? 0 : min(max(0, edge), content.bounds.width)
        if scaleClip.frame.width != width {
            scaleClip.setFrameSize(NSSize(width: width, height: Self.majorTickHeight))
        }
    }

    /// A scale of tick marks rising from the bottom edge, like the ruler of a dial. Each
    /// tick stands at a fixed moment of clock time (see `TimelineScale`); coarser ticks are
    /// taller and stronger. The scale runs evenly along the whole timeline, through
    /// pauses in recording too. Every tick is drawn at its own height here; those that
    /// stand taller for a while are drawn over these by the raised view.
    private func drawScale() {
        let from = max(TimeInterval((contentOrigin - leadingInset) / pointsPerSecond), 0)
        let to = TimeInterval((contentOrigin + content.frame.width - leadingInset) / pointsPerSecond)
        guard from <= to else { return }
        let marked = markerTicks
        for tick in scale.ticks(from: layout.start + from, to: layout.start + to) {
            if marked.contains(tick.date) {
                MarkerSymbol.color.setFill()
            } else {
                NSColor.labelColor.withAlphaComponent(Self.opacity(of: tick)).setFill()
            }
            // Flush with the bottom edge: the ticks grow out of the bar's boundary.
            NSRect(
                x: contentX(for: tick.date.timeIntervalSince(layout.start)) - Self.tickWidth / 2, y: 0,
                width: Self.tickWidth, height: Self.height(of: tick)
            ).fill()
        }
    }

    /// Has the raised ticks drawn for the moment shown now. Only the ticks around it and
    /// along the path it has just come can be raised; their view covers those, and stays
    /// with the content until it is drawn again.
    private func showRaisedTicks() {
        let middle = middle
        let scale = scale
        shownPlayheadTick = scale.momentTick(for: middle, on: layout)
        raisedView.needsDisplay = true
        guard let step = scale.momentTickStep else {
            raisedMoments = nil
            return raisedView.frame = .zero
        }
        let path = wake.reach(at: CACurrentMediaTime()) ?? middle...middle
        // What is drawn, and where a glide brings the drawing: the moment shown lies there.
        let shownMinX = min(scrollX, scrollX + displayShift), shownMaxX = max(scrollX, scrollX + displayShift) + bounds.width
        let visible = layout.clockDate(at: TimeInterval((shownMinX - leadingInset) / pointsPerSecond))...layout.clockDate(at: TimeInterval((shownMaxX - leadingInset) / pointsPerSecond))
        let from = max(min(path.lowerBound, middle).addingTimeInterval(-step), visible.lowerBound)
        let to = max(min(max(path.upperBound, middle).addingTimeInterval(step), visible.upperBound), from)
        raisedMoments = from...to
        let minX = (contentX(for: layout.offset(for: from)) - Self.currentTickWidth).rounded(.down)
        let maxX = (contentX(for: layout.offset(for: to)) + Self.currentTickWidth).rounded(.up)
        raisedView.frame = NSRect(x: minX, y: 0, width: maxX - minX, height: bounds.height)
    }

    /// Tells the wake where the moment shown is, and has the raised ticks drawn again when
    /// it has come to another tick. The tick it left then settles: for that long a display
    /// link keeps the raised ticks drawn.
    /// - Parameter redrawing: Whether to draw them on the same tick too, for content that was
    ///   laid out again. The wake is told first in any case: ticks drawn before it would hide
    ///   from it that the moment has come to another tick, and the tick left would stay raised.
    private func followMiddle(redrawing: Bool = false) {
        let time = CACurrentMediaTime()
        let middle = middle
        if motion.reducesMotion() { wake.reset() } else { wake.move(to: middle, at: time) }
        guard redrawing || scale.momentTick(for: middle, on: layout) != shownPlayheadTick else { return }
        // After a jump nothing settles: the wake holds only the moment arrived at.
        if wake.isActive(at: time) {
            settlingEnd = time + TimelineTickWake.duration
            if wakeLink == nil, window != nil {
                wakeLink = displayLink(target: self, selector: #selector(advanceWake))
                wakeLink?.add(to: .main, forMode: .common)
            }
        }
        showRaisedTicks()
    }

    /// Forgets the path of the moment shown, so that no tick is raised for what lay between
    /// the last position and the next. For a change of position that is a jump, however
    /// short: a scroll is a movement at any speed, and at a speed that crosses the
    /// whole view between two frames the raised ticks behind the playhead are all that
    /// shows it.
    private func endWake() {
        wake.reset()
        raisedView.needsDisplay = true
    }

    @objc private func advanceWake() {
        showRaisedTicks()
        if CACurrentMediaTime() >= settlingEnd {
            wakeLink?.invalidate()
            wakeLink = nil
        }
    }

    /// A tick that stands taller than its own height.
    struct RaisedTick: Equatable {
        let tick: TimelineScale.Tick
        let width: CGFloat
        let height: CGFloat
        let opacity: Double
        /// Whether it is the playhead tick, rather than settling from having been it.
        let isPlayheadTick: Bool
    }

    /// The ticks that stand taller than their own height at `time`, over the scale: the
    /// playhead tick, and behind it the ticks that have just handed that role on.
    func raisedTicks(at time: TimeInterval) -> [RaisedTick] {
        guard let raisedMoments else { return [] }
        let scale = scale
        // The moment shown moves continuously and the ticks are discrete, so the tick
        // nearest the middle stands for it; frames between two ticks share a tick. A tick
        // that is still fading in is too faint to be the playhead tick.
        let candidates = scale.ticks(from: raisedMoments.lowerBound, to: raisedMoments.upperBound).filter { $0.opacity >= 0.5 }
        let current = candidates.first { $0.date == shownPlayheadTick }
        // A tick is the playhead tick while the middle is within half a step of it.
        let reach = (scale.momentTickStep ?? 0) / 2
        let currentHeight = bounds.height - Self.currentTickTopInset
        var raised: [RaisedTick] = []
        for tick in candidates where tick != current {
            // A tick that has just handed the playhead tick on starts as tall, wide and bright
            // as the playhead tick and settles from there, so the playhead tick seems to leave a trail
            // instead of jumping from tick to tick. It handed over when the middle left
            // its reach, on whichever side that was last.
            let strength = max(
                wake.strength(of: tick.date.addingTimeInterval(-reach), at: time),
                wake.strength(of: tick.date.addingTimeInterval(reach), at: time)
            )
            guard strength > 0 else { continue }
            let height = Self.height(of: tick), opacity = Self.opacity(of: tick)
            raised.append(RaisedTick(
                tick: tick, width: Self.tickWidth + (Self.currentTickWidth - Self.tickWidth) * CGFloat(strength),
                height: height + (currentHeight - height) * CGFloat(strength), opacity: opacity + (1 - opacity) * strength, isPlayheadTick: false
            ))
        }
        if let current {
            // It passes behind the glass bars.
            let opacity = NSColor.labelColor.usingColorSpace(.sRGB)?.alphaComponent ?? 1
            raised.append(RaisedTick(tick: current, width: Self.currentTickWidth, height: currentHeight, opacity: Double(opacity), isPlayheadTick: true))
        }
        return raised
    }

    /// Draws each raised tick taller and wider than it is in the scale, at its opacity. The
    /// tick at its own height lies under this drawing, at its own opacity; over it, the color
    /// is laid on only as far as brings the two to the opacity asked for.
    private func drawRaisedTicks() {
        let marked = markerTicks
        let originX = raisedView.frame.minX
        for raised in raisedTicks(at: CACurrentMediaTime()) {
            let tick = raised.tick
            let x = contentX(for: layout.offset(for: tick.date)) - originX
            let rect = NSRect(x: x - raised.width / 2, y: 0, width: raised.width, height: raised.height)
            if marked.contains(tick.date) {
                MarkerSymbol.color.setFill()
                rect.fill()
                continue
            }
            let own = NSRect(x: x - Self.tickWidth / 2, y: 0, width: Self.tickWidth, height: Self.height(of: tick))
            let ownOpacity = Self.opacity(of: tick)
            let around = NSBezierPath(rect: rect)
            around.appendRect(own)
            around.windingRule = .evenOdd
            NSColor.labelColor.withAlphaComponent(raised.opacity).setFill()
            around.fill()
            NSColor.labelColor.withAlphaComponent(max(raised.opacity - ownOpacity, 0) / (1 - ownOpacity)).setFill()
            own.fill()
        }
    }

    // MARK: Pointer

    // A press becomes a drag once the pointer has moved a little; the timeline then moves
    // exactly as far as the pointer does, through pauses in recording as well. A press
    // released in place is a click, which jumps to that point.
    override func mouseDown(with event: NSEvent) {
        // The timeline is held from the press on: what moves it by itself stops first, so
        // the drag is measured from where it stands.
        onPress?()
        dragOrigin = (event.locationInWindow.x, scrollX)
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOrigin else { return }
        let distance = event.locationInWindow.x - dragOrigin.pointerX
        if !isDragging, abs(distance) >= Self.dragThreshold {
            isDragging = true
            NSCursor.closedHand.push()
        }
        guard isDragging else { return }
        // Dragging right brings earlier content under the pointer, like dragging paper.
        let maximumX = max(contentWidth - bounds.width, 0)
        onDrag?(min(max(dragOrigin.scrollX - distance, 0), maximumX))
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = isDragging
        isDragging = false
        dragOrigin = nil
        if wasDragging {
            NSCursor.pop()
        } else {
            onSelectOffset?(offset(atX: convert(event.locationInWindow, from: nil).x))
        }
        onRelease?()
    }
}
