import AppKit

/// A row of the sidebar of Settings: a pane by its symbol and name, or a result of the
/// search by its title with the place it is in under it.
final class SettingsSidebarCellView: NSTableCellView {
    private let symbol = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let context = NSTextField(labelWithString: "")

    /// - Parameter isResult: Whether the row is a result of the search, not a pane.
    init(identifier: NSUserInterfaceItemIdentifier, isResult: Bool) {
        super.init(frame: .zero)
        self.identifier = identifier
        title.lineBreakMode = .byTruncatingTail
        context.lineBreakMode = .byTruncatingTail
        context.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        context.textColor = .secondaryLabelColor
        let text = NSStackView(views: [title, context])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        for view in [symbol, text] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            symbol.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 12), symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 30), text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        imageView = symbol
        // The list styles the text field it knows of as a whole, bold while selected. A
        // result's title is set by the words that matched, so the list is not told of it.
        if !isResult { textField = title }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(title: NSAttributedString, context: String?, symbolName: String) {
        self.title.attributedStringValue = title
        self.context.stringValue = context ?? ""
        self.context.isHidden = context == nil
        symbol.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
    }
}
