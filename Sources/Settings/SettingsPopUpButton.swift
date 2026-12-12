import AppKit

/// The pop-up button of a grouped form in System Settings: the value in the label colour
/// and the up and down chevrons in a small round chip; under the pointer, one rounded bezel
/// around both. SwiftUI draws it only inside a grouped `Form`, whose own plate would stand
/// over the group's, and AppKit has no bezel style for it, so it is drawn here to the
/// system's measures. The menu, the keyboard and VoiceOver are the pop-up button's own;
/// only the drawing is replaced.
final class SettingsPopUpButton: NSPopUpButton {
    /// From the bezel's leading edge to the value.
    static let leading: CGFloat = 12
    /// From the value's widest choice to the chip.
    static let gap: CGFloat = 6
    static let chip: CGFloat = 20
    /// From the chip to the bezel's trailing edge.
    static let trailing: CGFloat = 3.5
    static let height: CGFloat = 24
    static let cornerRadius: CGFloat = 6

    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    init(options: [String]) {
        super.init(frame: .zero, pullsDown: false)
        isBordered = false
        addItems(withTitles: options)
        translatesAutoresizingMaskIntoConstraints = false
        // As the form's, the bezel shows under the pointer in any window, key or not. The
        // area follows the visible rectangle, so it is made once.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isEnabled: Bool {
        didSet { if !isEnabled { isHovered = false }; needsDisplay = true }
    }

    /// The value stands at the leading edge of the row's text and the chip at its trailing
    /// edge; the hover bezel reaches out past both.
    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: Self.leading, bottom: 0, right: Self.trailing)
    }

    override var intrinsicContentSize: NSSize {
        let font = self.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let widest = itemTitles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        // The size of the alignment rectangle: the bezel's ends are its insets.
        return NSSize(width: ceil(widest) + Self.gap + Self.chip, height: Self.height)
    }

    override var firstBaselineOffsetFromTop: CGFloat {
        let font = self.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        return (Self.height - (font.ascender - font.descender)) / 2 + font.ascender
    }

    override var lastBaselineOffsetFromBottom: CGFloat { Self.height - firstBaselineOffsetFromTop }

    override func mouseEntered(with event: NSEvent) { isHovered = isEnabled }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovered = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds
        let fill = NSColor.secondarySystemFill.withAlphaComponent(NSColor.secondarySystemFill.alphaComponent * (isEnabled ? 1 : 0.5))
        if isHovered {
            fill.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Self.cornerRadius, yRadius: Self.cornerRadius).fill()
        }
        let font = self.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let color: NSColor = isEnabled ? .labelColor : .tertiaryLabelColor
        let title = titleOfSelectedItem ?? ""
        let chipRect = NSRect(x: bounds.maxX - Self.trailing - Self.chip, y: (bounds.height - Self.chip) / 2, width: Self.chip, height: Self.chip)
        let isRightToLeft = userInterfaceLayoutDirection == .rightToLeft
        let chip = isRightToLeft ? NSRect(x: bounds.maxX - chipRect.maxX, y: chipRect.minY, width: Self.chip, height: Self.chip) : chipRect
        let text = (title as NSString).size(withAttributes: [.font: font])
        let baseline = firstBaselineOffsetFromTop
        let textOrigin = NSPoint(
            x: isRightToLeft ? bounds.maxX - Self.leading - text.width : Self.leading,
            y: isFlipped ? baseline - font.ascender : bounds.height - baseline + font.descender
        )
        (title as NSString).draw(at: textOrigin, withAttributes: [.font: font, .foregroundColor: color])
        if !isHovered {
            fill.setFill()
            NSBezierPath(ovalIn: chip).fill()
        }
        if let symbol = Self.chevrons(color: color) {
            let size = symbol.size
            symbol.draw(in: NSRect(x: chip.midX - size.width / 2, y: chip.midY - size.height / 2, width: size.width, height: size.height))
        }
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: Self.cornerRadius, yRadius: Self.cornerRadius).fill()
    }

    private static func chevrons(color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .bold).applying(.init(paletteColors: [color])))
    }
}

