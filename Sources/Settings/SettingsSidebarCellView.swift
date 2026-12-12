import AppKit

/// A row of the sidebar of Settings: a pane by its symbol and name, or a result of the
/// search by its title with the place it is in under it. The symbol and the title are the
/// cell's own image view and text field, which the list styles; each text is one line, cut
/// at its end when the sidebar is too narrow for it, and the row is as high as they are.
final class SettingsSidebarCellView: NSTableCellView {
    /// The room for a symbol, so that titles begin on one line whatever their symbols' widths.
    private static let symbolWidth: CGFloat = 20
    /// The space over and under a row's text, besides what the list gives every row.
    private static let edge: CGFloat = 6
    private let place = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let symbol = NSImageView()
        let title = NSTextField(labelWithString: "")
        place.font = .preferredFont(forTextStyle: .subheadline)
        place.textColor = .secondaryLabelColor
        for label in [title, place] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [title, place])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        for view in [symbol, text] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            symbol.widthAnchor.constraint(equalToConstant: Self.symbolWidth),
            symbol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: 8), text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            text.topAnchor.constraint(equalTo: topAnchor, constant: Self.edge), text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.edge),
        ])
        imageView = symbol
        textField = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The place of a result, under its title. `nil` for a pane.
    var placeField: NSTextField { place }

    func show(title: NSAttributedString, place: String?, symbolName: String) {
        textField?.attributedStringValue = title
        self.place.stringValue = place ?? ""
        self.place.isHidden = place == nil
        imageView?.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        // A title that is cut is read whole in its help tag.
        textField?.allowsExpansionToolTips = true
        self.place.allowsExpansionToolTips = true
    }
}
