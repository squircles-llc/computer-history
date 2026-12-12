import AppKit

/// A row of the list of apps to exclude: the app's icon, its name and a switch, laid out as
/// a row of a group is.
final class ExcludedApplicationCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("excludedApplication")

    let toggle = NSSwitch()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let separator = SettingsGroupView.makeSeparator()
    private let mark = SettingsFillView(fill: NSColor.selectedContentBackgroundColor.withAlphaComponent(0.3))

    init(iconPoints: CGFloat) {
        super.init(frame: .zero)
        identifier = Self.identifier
        mark.alphaValue = 0
        iconView.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toggle.controlSize = .mini
        for view in [mark, iconView, label, toggle, separator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let inset = SettingsRowView.inset
        NSLayoutConstraint.activate([
            mark.topAnchor.constraint(equalTo: topAnchor), mark.bottomAnchor.constraint(equalTo: bottomAnchor),
            mark.leadingAnchor.constraint(equalTo: leadingAnchor), mark.trailingAnchor.constraint(equalTo: trailingAnchor),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: iconPoints), iconView.heightAnchor.constraint(equalToConstant: iconPoints),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            toggle.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor), separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        imageView = iconView
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var name: String { label.stringValue }

    /// Shows the app's name, the parts that a search matched set heavier.
    func show(name: String, matches: [Range<String.Index>]) {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let text = NSMutableAttributedString(string: name, attributes: [.font: font])
        for range in matches { text.addAttribute(.font, value: NSFont.systemFont(ofSize: font.pointSize, weight: .bold), range: NSRange(range, in: name)) }
        label.attributedStringValue = text
        toggle.setAccessibilityLabel(name)
    }

    var icon: NSImage? {
        get { iconView.image }
        set { iconView.image = newValue }
    }

    /// Whether a line parts the row from the next one; the last row has none.
    var showsSeparator: Bool {
        get { !separator.isHidden }
        set { separator.isHidden = !newValue }
    }

    /// Marks the row as the one that was looked for.
    func flash() { mark.flash() }
}
