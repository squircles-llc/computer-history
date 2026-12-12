import AppKit

/// What a list in a group says in place of its rows while it has none to show: a line in
/// the secondary colour at the middle of the space of one row, as the system's lists say
/// "No Items". It has a row's height and a row's insets at its sides.
final class SettingsListPlaceholder: NSView {
    private let label: NSTextField

    init(text: String) {
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        let inset = SettingsRowView.inset
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: SettingsRowView.minimumHeight),
            label.centerYAnchor.constraint(equalTo: centerYAnchor), label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: inset),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -inset),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    /// Where the words are, in the placeholder's own space.
    var textFrame: NSRect { label.frame }

    /// Whether the list cannot be used now; the line is fainter then.
    var isDimmed = false {
        didSet { label.textColor = isDimmed ? .tertiaryLabelColor : .secondaryLabelColor }
    }
}
