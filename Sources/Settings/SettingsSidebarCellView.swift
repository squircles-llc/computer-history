import AppKit

/// A row of the sidebar of Settings: a pane by its symbol and name, or a result of the
/// search by its title with the place it is in under it, the parts of the place parted by
/// a chevron as the system parts the steps of a path. The symbol and the title are the
/// cell's own image view and text field, which the list styles. A title is shown whole, on
/// more lines when the sidebar is too narrow for one; the place is one line, cut at its end;
/// and the row is as high as they are.
final class SettingsSidebarCellView: NSTableCellView {
    /// The room for a symbol, so that titles begin on one line whatever their symbols' widths.
    /// A symbol is centred in it at its own size, never scaled: a wider one reaches past it.
    private static let symbolWidth: CGFloat = 20
    /// The space over and under a row's text, besides what the list gives every row.
    private static let edge: CGFloat = 6
    private let place = NSTextField(labelWithString: "")
    private var parts: [String] = []
    private var title = NSAttributedString()
    private var symbol: NSImage?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let symbol = NSImageView()
        symbol.imageScaling = .scaleNone
        let room = NSLayoutGuide()
        addLayoutGuide(room)
        let title = NSTextField(labelWithString: "")
        place.font = .preferredFont(forTextStyle: .subheadline)
        // A title is shown whole, on as many lines as it needs; the place is one line.
        title.lineBreakMode = .byWordWrapping
        title.cell?.wraps = true
        title.maximumNumberOfLines = 0
        title.setContentCompressionResistancePriority(.required, for: .vertical)
        place.lineBreakMode = .byTruncatingTail
        place.maximumNumberOfLines = 1
        for label in [title, place] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let text = NSStackView(views: [title, place])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        for view in [symbol, text] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            room.widthAnchor.constraint(equalToConstant: Self.symbolWidth), room.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            symbol.centerXAnchor.constraint(equalTo: room.centerXAnchor), symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: room.trailingAnchor, constant: 8), text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            text.topAnchor.constraint(equalTo: topAnchor, constant: Self.edge), text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.edge),
        ])
        imageView = symbol
        textField = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The place of a result, under its title. `nil` for a pane.
    var placeField: NSTextField { place }

    /// `place` is where a result is, the outermost part first; empty for a pane.
    func show(title: NSAttributedString, place parts: [String], locale: Locale, symbolName: String) {
        self.title = title
        self.parts = parts
        place.isHidden = parts.isEmpty
        symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        showColors()
        // The place is read as its parts, not as the symbol between them.
        place.setAccessibilityLabel(parts.formatted(.list(type: .and, width: .narrow).locale(locale)))
        // A title that is cut is read whole in its help tag.
        textField?.allowsExpansionToolTips = true
        place.allowsExpansionToolTips = true
    }

    // The list tells a row's cell when the row is drawn on the selection's colour.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if backgroundStyle != oldValue { showColors() } }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        showColors()
    }

    /// On the emphasized selection, which a source list fills with the accent colour, AppKit
    /// draws a row's text and symbol white whatever the accent, while its controls on the
    /// accent (a checkbox's mark, a selected segment, a highlighted menu item) turn black on
    /// a light one. The row takes the colour those controls take (`AccentContent`). The text
    /// takes it as the field's colour, which the selection keeps. The selection draws a
    /// template symbol white whatever its tint, so the symbol is given in the colour itself
    /// (`symbol(_:in:)`). Elsewhere the list's own colours hold: the label colour, and the
    /// template symbol the list tints.
    private func showColors() {
        let content: NSColor? = backgroundStyle == .emphasized ? AccentContent.color(in: effectiveAppearance) : nil
        textField?.attributedStringValue = title
        textField?.textColor = content ?? .labelColor
        imageView?.image = content.flatMap { color in symbol.map { Self.symbol($0, in: color) } } ?? symbol
        place.attributedStringValue = Self.placeLine(
            parts, font: place.font ?? .preferredFont(forTextStyle: .subheadline), layoutDirection: userInterfaceLayoutDirection,
            textColor: content?.withAlphaComponent(0.8) ?? .secondaryLabelColor,
            chevronColor: content?.withAlphaComponent(0.6) ?? .tertiaryLabelColor
        )
    }

    /// A template symbol drawn in one colour, as the selection draws it in white: the
    /// template's own coverage, which holds the opacity of each layer in the symbol's own
    /// rendering mode, filled with the colour. A symbol configuration cannot give this: a
    /// hierarchical colour makes layers lighter in a symbol that the selection draws in one
    /// opacity (`eye.slash`), and a palette colour draws every layer at full opacity.
    static func symbol(_ template: NSImage, in color: NSColor) -> NSImage {
        let image = NSImage(size: template.size, flipped: false) { rect in
            template.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.alignmentRect = template.alignmentRect
        image.accessibilityDescription = template.accessibilityDescription
        return image
    }

    /// The parts of a place on one line, the outermost first in reading order, with a chevron
    /// that points onward between each two: the symbol at the text's size, centred on the
    /// height of its small letters, with a thin space on each side.
    static func placeLine(
        _ parts: [String], font: NSFont, layoutDirection: NSUserInterfaceLayoutDirection, textColor: NSColor, chevronColor: NSColor
    ) -> NSAttributedString {
        let isRightToLeft = layoutDirection == .rightToLeft
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        // The line reads from the side the interface does, whatever script a name is in.
        paragraph.baseWritingDirection = isRightToLeft ? .rightToLeft : .leftToRight
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor, .paragraphStyle: paragraph]
        let line = NSMutableAttributedString()
        for (index, part) in parts.enumerated() {
            if index > 0 {
                line.append(NSAttributedString(string: "\u{2009}", attributes: attributes))
                let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular, scale: .small)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [chevronColor]))
                // A picture in a text is not mirrored: `chevron.forward` in a paragraph that reads from
                // the right is drawn pointing right. So the side is chosen here.
                if let chevron = NSImage(systemSymbolName: isRightToLeft ? "chevron.left" : "chevron.right", accessibilityDescription: nil)?
                    .withSymbolConfiguration(configuration) {
                    let attachment = NSTextAttachment()
                    attachment.image = chevron
                    attachment.bounds = NSRect(x: 0, y: (font.xHeight - chevron.size.height) / 2, width: chevron.size.width, height: chevron.size.height)
                    let mark = NSMutableAttributedString(attachment: attachment)
                    mark.addAttributes(attributes, range: NSRange(location: 0, length: mark.length))
                    line.append(mark)
                }
                line.append(NSAttributedString(string: "\u{2009}", attributes: attributes))
            }
            line.append(NSAttributedString(string: part, attributes: attributes))
        }
        return line
    }
}
