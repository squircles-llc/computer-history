import AppKit

/// A row of the list of apps to exclude: a checkbox, the app's icon in a box of its final
/// size from the first layout, and its name.
final class ExcludedAppCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("excludedApp")

    let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init(iconPoints: CGFloat) {
        super.init(frame: .zero)
        identifier = Self.identifier
        iconView.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [checkbox, iconView, label])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: iconPoints),
            iconView.heightAnchor.constraint(equalToConstant: iconPoints),
        ])
        imageView = iconView
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var name: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            checkbox.setAccessibilityLabel(newValue)
        }
    }

    var icon: NSImage? {
        get { iconView.image }
        set { iconView.image = newValue }
    }
}
