import AppKit

/// A row of a list of Settings: a picture and a name, laid out as a row of a group is, and
/// under the name, where one is given, what tells it from another of the same name.
class SettingsListCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let separator = SettingsGroupView.makeSeparator()
    private let mark = SettingsFillView(fill: NSColor.selectedContentBackgroundColor.withAlphaComponent(0.3))

    init(identifier: NSUserInterfaceItemIdentifier, iconPoints: CGFloat) {
        super.init(frame: .zero)
        self.identifier = identifier
        mark.alphaValue = 0
        iconView.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [mark, iconView, label, separator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let inset = SettingsRowView.inset
        NSLayoutConstraint.activate([
            mark.topAnchor.constraint(equalTo: topAnchor), mark.bottomAnchor.constraint(equalTo: bottomAnchor),
            mark.leadingAnchor.constraint(equalTo: leadingAnchor), mark.trailingAnchor.constraint(equalTo: trailingAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: iconPoints), iconView.heightAnchor.constraint(equalToConstant: iconPoints),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor), separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -inset),
        ])
        imageView = iconView
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var name: String { label.stringValue.components(separatedBy: "\n").first ?? "" }

    /// Shows the name, the parts that a search matched set heavier, and under it the detail
    /// in the secondary colour, as a row's note.
    func show(name: String, detail: String? = nil, matches: [Range<String.Index>] = []) {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let text = NSMutableAttributedString(string: name, attributes: [.font: font])
        for range in matches { text.addAttribute(.font, value: NSFont.systemFont(ofSize: font.pointSize, weight: .bold), range: NSRange(range, in: name)) }
        if let detail {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            text.append(NSAttributedString(string: "\n" + detail, attributes: [
                .font: NSFont.preferredFont(forTextStyle: .subheadline), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
            ]))
        }
        label.attributedStringValue = text
        self.detail = detail
    }

    /// What is shown under the name; `nil` when nothing is.
    private(set) var detail: String?

    var icon: NSImage? {
        get { iconView.image }
        set { iconView.image = newValue }
    }

    /// Whether a line parts the row from the next one; the last row has none.
    var showsSeparator: Bool {
        get { !separator.isHidden }
        set { separator.isHidden = !newValue }
    }

    /// Whether the row is marked now.
    var isMarked: Bool { mark.alphaValue > 0 }

    /// Marks the row as the one that was looked for.
    func flash(motion: Motion, clock: any Clock<Duration>) { mark.flash(motion: motion, clock: clock) }
}
