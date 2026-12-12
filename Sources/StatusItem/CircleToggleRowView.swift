import AppKit

/// A menu row with a symbol in a circle, a title and a subtitle, turned on and off by choosing
/// it, as the system's menu bar menus show their networks and sound outputs. It is laid out as
/// AppKit lays out a menu item with a subtitle and an image, with more space between the two;
/// while its item cannot be chosen, it is dimmed as such an item is.
final class CircleToggleRowView: MenuToggleRowView {
    /// The height AppKit gives a menu item with a subtitle.
    static let height: CGFloat = 36
    /// Where AppKit places a 26-point image in a menu item.
    static let imageX: CGFloat = 15
    /// The space between the circle and the text. AppKit's menu item leaves 5 points between
    /// such an image and its title, which crowds a filled circle, and the system's spacing
    /// between sibling views is 8; Control Center's rows of networks and outputs leave about 10.
    static let textSpacing: CGFloat = 10
    /// The space AppKit leaves after the text.
    static let trailingMargin: CGFloat = 14

    private let symbolName: String
    private let circle = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let title: String
    private(set) var subtitle: String
    private(set) var isOn = false
    /// Whether the source is recorded now, which fills the circle; a source can be on and not
    /// recorded.
    private(set) var isRecording = false

    init(symbolName: String, title: String, subtitle: String, target: AnyObject, action: Selector) {
        self.symbolName = symbolName
        self.title = title
        self.subtitle = subtitle
        super.init(height: Self.height, highlightsOnHover: true, target: target, action: action)
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        // The row speaks for itself, as one switch.
        label.setAccessibilityElement(false)
        circle.setAccessibilityElement(false)
        circle.imageScaling = .scaleNone
        for view in [circle, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            circle.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.imageX),
            circle.centerYAnchor.constraint(equalTo: centerYAnchor),
            circle.widthAnchor.constraint(equalToConstant: CircleSymbol.diameter),
            circle.heightAnchor.constraint(equalToConstant: CircleSymbol.diameter),
            label.leadingAnchor.constraint(equalTo: circle.trailingAnchor, constant: Self.textSpacing),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.trailingMargin),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        setAccessibilityLabel(title)
        setAccessibilityHelp(subtitle)
    }

    /// Shows whether the row's switch is on, whether its source is recorded and what it says
    /// under its title, and whether its item can be chosen now.
    func update(isOn: Bool, status: StatusItemController.SourceStatus) {
        let changes = isOn != self.isOn
        self.isOn = isOn
        isRecording = status.isRecording
        subtitle = status.text
        setAccessibilityHelp(status.text)
        circle.image = CircleSymbol.image(symbolName: symbolName, isOn: isRecording)
        // Dimmed with the text, in the colours of text that cannot be chosen.
        circle.alphaValue = isEnabled ? 1 : 0.5
        let titleColor: NSColor = isEnabled ? .labelColor : .tertiaryLabelColor
        let text = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: titleColor])
        text.append(NSAttributedString(string: "\n" + self.subtitle, attributes: [
            .font: NSFont.menuFont(ofSize: 11), .foregroundColor: isEnabled ? NSColor.secondaryLabelColor : .tertiaryLabelColor,
        ]))
        label.attributedStringValue = text
        setAccessibilityValue(NSNumber(value: isOn))
        // A control of the app's own says when its value changes, as a system switch does.
        if changes { NSAccessibility.post(element: self, notification: .valueChanged) }
        setAccessibilityEnabled(isEnabled)
        setContentWidth(fittingSize.width)
        needsDisplay = true
    }
}
