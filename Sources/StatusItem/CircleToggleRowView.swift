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
    /// The space between a network's circle and its name in the Wi‑Fi menu.
    static let textSpacing: CGFloat = 8
    /// The space AppKit leaves after the text.
    static let trailingMargin: CGFloat = 14

    private let symbolName: String
    private let circle = NSImageView()
    /// A second action only while the source can record part of what was requested.
    var onAllow: ((Permission) -> Void)?
    private(set) var permissionButton: NSButton?
    private var permission: Permission?
    private var selectsPermission = false {
        didSet { permissionButton?.highlight(selectsPermission) }
    }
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
        updatePermission(status.partlyMissing)
        setAccessibilityHelp(status.partlyMissing.map { LocalizedText.facts([status.text, $0.consequence]) } ?? status.text)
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

    /// The row stays a single switch to VoiceOver. The action on its button is also on
    /// the switch, so a user need not navigate into a switch to find it.
    private func updatePermission(_ next: Permission?) {
        guard next != permission else { return }
        selectsPermission = false
        permission = next
        permissionButton?.removeFromSuperview()
        permissionButton = nil
        setAccessibilityCustomActions(nil)
        guard let next else { return }
        let button = NSButton()
        let title = next == .systemAudio
            ? String(localized: "menu.audio.allowMac", defaultValue: "Allow Mac Audio…", comment: "A button in the Audio row of the menu. It asks for permission to record the sound the Mac plays. The microphone is already allowed.")
            : next.allowTitle
        button.title = title
        button.controlSize = .small
        button.bezelStyle = .push
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.refusesFirstResponder = true
        button.toolTip = LocalizedText.facts([next.allowTitle, next.consequence])
        button.setAccessibilityElement(false)
        button.target = self
        button.action = #selector(pressPermissionButton(_:))
        button.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: Self.textSpacing),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.trailingMargin),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        permissionButton = button
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: title) { [weak self] in
            guard let self, self.permission == next, self.isEnabled else { return false }
            self.allowPermission()
            return true
        }])
    }

    @objc private func pressPermissionButton(_ sender: NSButton) {
        guard sender === permissionButton else { return }
        allowPermission()
    }

    private func allowPermission() {
        guard isEnabled, let permission else { return }
        onAllow?(permission)
    }

    /// AppKit moves vertically between items. Tab or the arrow toward the button selects
    /// the other action within the same item, as the arrows move inside a control.
    override func keyDown(with event: NSEvent) {
        guard permission != nil else { return super.keyDown(with: event) }
        switch event.charactersIgnoringModifiers {
        case "\t", "\u{19}": selectsPermission.toggle()
        case "\u{f702}": selectsPermission = userInterfaceLayoutDirection == .rightToLeft
        case "\u{f703}": selectsPermission = userInterfaceLayoutDirection == .leftToRight
        case "\r", "\u{3}", " ":
            if selectsPermission { allowPermission() } else { toggle() }
        default: super.keyDown(with: event)
        }
    }

    override func clearHover() {
        super.clearHover()
        if selectsPermission { selectsPermission = false }
    }

    override func viewWillDraw() {
        if selectsPermission && enclosingMenuItem?.isHighlighted != true { selectsPermission = false }
        super.viewWillDraw()
    }
}
