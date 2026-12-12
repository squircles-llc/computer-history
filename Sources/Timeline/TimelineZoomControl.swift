import AppKit

/// The timeline's zoom control: a round glass button that opens into a glass platter.
///
/// Collapsed, it is a standard glass button, so it looks and reacts (hover, press) exactly
/// like the buttons beside it. Clicking it swaps the button for a platter, one single
/// piece of glass that starts as the same circle and grows to the left, with a slider on
/// the left and the zoom symbol on the right, in the very place the button's symbol was.
/// Clicking the symbol draws the platter back in and the button returns. The control keeps
/// its trailing edge fixed, so place it by that edge.
///
/// The two states are separate views because overlapping pieces of glass do not fuse: a
/// platter laid behind a glass button hides the button's symbol and shows two shapes when
/// pressed.
final class TimelineZoomControl: NSView {
    /// The zoom level, between the bounds of the range given at creation.
    var value: Double {
        get { slider.doubleValue }
        set {
            slider.doubleValue = newValue
            updateValueDescription()
        }
    }

    /// Called when the user moves the slider.
    var onChange: ((Double) -> Void)?

    /// Called when the control begins to open or close: its glass then stands over another
    /// part of the picture (`restingBounds`).
    var onExpansionChange: (() -> Void)?

    /// What a zoom level means to the user, which VoiceOver says as the slider's value in
    /// place of the number: how long a stretch of time the timeline shows.
    var valueDescription: ((Double) -> String)? {
        didSet { updateValueDescription() }
    }

    private(set) var isExpanded = false

    private static var zoomTitle: String { String(localized: "Zoom", comment: "A button of the timeline that shows how far the timeline is zoomed in, and changes it.") }
    /// A scale with a minus and a plus, the scale's ticks lighter than the signs.
    private static var symbol: NSImage { LayeredSymbol.system("minus.plus.lines.measurement.horizontal.aligned.bottom") }
    private static let sliderWidth: CGFloat = 140
    private static let sliderLeadingInset: CGFloat = 14

    /// The collapsed state: a standard glass button.
    private lazy var button = NSButton.glass(
        symbol: Self.symbol, label: Self.zoomTitle, shape: .circle, target: self, action: #selector(toggle)
    )
    /// The expanded state: one piece of glass holding the slider and the symbol.
    private let platter = NSGlassEffectView()
    private let slider: NSSlider
    /// Draws the symbol on the platter, in the rectangle the glass button draws its own.
    private let platterSymbol = NSImageView()
    /// The clickable area around the platter's symbol: the circle the button occupied.
    private let platterSymbolButton = NSButton(title: "", target: nil, action: nil)
    private var widthConstraint: NSLayoutConstraint!

    /// How the platter opens and closes.
    private let motion: Motion

    /// - Parameter motion: How the platter opens and closes.
    init(range: ClosedRange<Double>, value: Double, motion: Motion) {
        self.motion = motion
        slider = NSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound, target: nil, action: nil)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        slider.target = self
        slider.action = #selector(sliderDidChange)
        slider.setAccessibilityLabel(String(localized: "Zoom Level", comment: "What VoiceOver says of the slider that zooms the timeline."))
        // The platter's symbol stands in for the button's: the same image, drawn where and
        // as large as the button draws it (see `layout()`), in the label color a glass
        // button gives its symbol.
        platterSymbol.imageScaling = .scaleProportionallyUpOrDown
        platterSymbol.contentTintColor = .labelColor
        platterSymbolButton.isBordered = false
        platterSymbolButton.isTransparent = true
        platterSymbolButton.target = self
        platterSymbolButton.action = #selector(toggle)
        platterSymbolButton.setAccessibilityLabel(Self.zoomTitle)
        platterSymbolButton.toolTip = Self.zoomTitle

        let platterContent = NSView()
        // The symbol goes in first, placed by frame in `layout()` from the button's own
        // image rectangle; the click target is added after it, so it lies on top and a
        // click on the symbol reaches it.
        platterContent.addSubview(platterSymbol)
        for subview in [slider, platterSymbolButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            platterContent.addSubview(subview)
        }
        platter.contentView = platterContent
        platter.effectIsInteractive = true
        platter.translatesAutoresizingMaskIntoConstraints = false
        platter.isHidden = true
        addSubview(platter)
        addSubview(button)

        // Collapsed, the control is exactly its button. Open, the platter is as wide as the
        // slider asks where the row has room, and gives way where it has not: on a narrow
        // screen, or beside long words.
        widthConstraint = widthAnchor.constraint(equalTo: button.widthAnchor)
        widthConstraint.priority = .defaultHigh - 1
        // The slider's trailing edge gives way while the platter is narrower than the slider,
        // so it is below the control's width.
        let sliderTrailing = slider.trailingAnchor.constraint(equalTo: platterSymbolButton.leadingAnchor)
        sliderTrailing.priority = widthConstraint.priority - 1
        NSLayoutConstraint.activate([
            widthConstraint,
            widthAnchor.constraint(greaterThanOrEqualTo: button.widthAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
            // The platter is the whole control: a circle when collapsed, like the button.
            platter.leadingAnchor.constraint(equalTo: leadingAnchor),
            platter.trailingAnchor.constraint(equalTo: trailingAnchor),
            platter.topAnchor.constraint(equalTo: topAnchor),
            platter.bottomAnchor.constraint(equalTo: bottomAnchor),
            // The click target occupies the button's place at the trailing end.
            platterSymbolButton.trailingAnchor.constraint(equalTo: platterContent.trailingAnchor),
            platterSymbolButton.topAnchor.constraint(equalTo: platterContent.topAnchor),
            platterSymbolButton.bottomAnchor.constraint(equalTo: platterContent.bottomAnchor),
            platterSymbolButton.widthAnchor.constraint(equalTo: platterSymbolButton.heightAnchor),
            slider.leadingAnchor.constraint(equalTo: platterContent.leadingAnchor, constant: Self.sliderLeadingInset),
            sliderTrailing,
            slider.centerYAnchor.constraint(equalTo: platterContent.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // The platter's symbol is placed by asking the glass button where it draws its image,
    // so the symbol stays on the same pixels when one view replaces the other.
    override func layout() {
        super.layout()
        guard let cell = button.cell as? NSButtonCell, let superview = platterSymbol.superview else { return }
        platterSymbol.image = button.image
        platterSymbol.frame = superview.convert(cell.imageRect(forBounds: button.bounds), from: button)
    }

    // The platter is a capsule at any width: a circle when collapsed.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        platter.cornerRadius = newSize.height / 2
    }

    @objc private func toggle() {
        setExpanded(!isExpanded, animated: true)
    }

    /// Where the control stands once it has opened or closed, in its own coordinates: while
    /// the platter grows or shrinks, the place it is going to.
    var restingBounds: NSRect {
        let width = button.frame.width + extraWidth(isExpanded: isExpanded)
        // The trailing edge stays where it is.
        let minX = userInterfaceLayoutDirection == .rightToLeft ? bounds.minX : bounds.maxX - width
        return NSRect(x: minX, y: bounds.minY, width: width, height: bounds.height)
    }

    private func extraWidth(isExpanded: Bool) -> CGFloat {
        isExpanded ? Self.sliderLeadingInset + Self.sliderWidth : 0
    }

    /// Writes what VoiceOver says of the slider's value.
    func updateValueDescription() {
        slider.setAccessibilityValueDescription(valueDescription?(slider.doubleValue))
    }

    func setExpanded(_ isExpanded: Bool, animated: Bool) {
        guard isExpanded != self.isExpanded else { return }
        self.isExpanded = isExpanded
        defer { onExpansionChange?() }
        // Expanded, the control adds room for the slider to the left of the symbol.
        let extraWidth = extraWidth(isExpanded: isExpanded)
        // The platter is on screen whenever the control is wider than its button. While it
        // is exactly the button's circle, either view can stand for the other.
        if isExpanded { showPlatter(true) }
        guard animated else {
            widthConstraint.constant = extraWidth
            slider.alphaValue = isExpanded ? 1 : 0
            showPlatter(isExpanded)
            return
        }
        // The width is animated through its constraint, which lays the control out anew on
        // every frame. The trailing edge is held by a constraint, so the symbol cannot
        // move, and the platter, its corner radius and its slider are resized together.
        motion.animate(0.25, {
            widthConstraint.animator().constant = extraWidth
            slider.animator().alphaValue = isExpanded ? 1 : 0
        }, {
            // Still collapsed once the platter has drawn in: hand back to the button.
            if !self.isExpanded { self.showPlatter(false) }
        })
    }

    private func showPlatter(_ showsPlatter: Bool) {
        platter.isHidden = !showsPlatter
        button.isHidden = showsPlatter
    }

    @objc private func sliderDidChange() {
        updateValueDescription()
        onChange?(slider.doubleValue)
    }
}
