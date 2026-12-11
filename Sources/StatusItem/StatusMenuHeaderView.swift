import AppKit

/// The first row of the menu bar menu: the app's name, a line under it that says whether the
/// app is recording, and a switch at the trailing edge that turns recording on and off.
///
/// The menu's selection is drawn by AppKit behind this view as behind any item; while the item
/// is highlighted the text takes the emphasized style that goes with it. The switch does not
/// take the keyboard: the arrow keys select the row as a menu item, and Return or Space sends
/// the item's action.
final class StatusMenuHeaderView: NSView {
    /// The height AppKit gives a menu item with a subtitle, so that the header and the rows
    /// under it are the same height.
    static let height: CGFloat = 36
    /// Where AppKit places the title in a menu item without an image, and the same margin at
    /// the trailing edge.
    static let margin: CGFloat = 14

    let toggle = NSSwitch()
    private let label = NSTextField(labelWithString: "")
    private let title: String
    private var status = ""
    private var isHighlighted = false

    init(title: String, target: AnyObject, action: Selector) {
        self.title = title
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: Self.height))
        autoresizingMask = .width
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        toggle.controlSize = .mini
        toggle.target = target
        toggle.action = action
        toggle.refusesFirstResponder = true
        for view in [label, toggle] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            toggle.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: Self.margin),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.margin),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows whether recording is on, and what the status line says.
    func update(isOn: Bool, status: String) {
        toggle.state = isOn ? .on : .off
        self.status = status
        label.attributedStringValue = text
        toggle.setAccessibilityLabel(title)
        toggle.setAccessibilityHelp(status)
        // The width the menu needs: the text, the switch and the margins.
        setFrameSize(NSSize(width: Self.margin + label.intrinsicContentSize.width + Self.margin + toggle.intrinsicContentSize.width + Self.margin, height: Self.height))
    }

    /// The title in the menu's font, bold as a header, and the status line under it in the
    /// menu's subtitle style: the menu's font at 11 points in the secondary colour. On the
    /// menu's selection both take the colour of a selected menu item's text.
    private var text: NSAttributedString {
        let selected = NSColor.selectedMenuItemTextColor
        let text = NSMutableAttributedString(string: title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize), .foregroundColor: isHighlighted ? selected : .labelColor,
        ])
        text.append(NSAttributedString(string: "\n" + status, attributes: [
            .font: NSFont.menuFont(ofSize: 11), .foregroundColor: isHighlighted ? selected : .secondaryLabelColor,
        ]))
        return text
    }

    /// The status line as shown; tests read it.
    var statusLine: String { status }

    override func viewWillDraw() {
        let isHighlighted = enclosingMenuItem?.isHighlighted == true
        if isHighlighted != self.isHighlighted {
            self.isHighlighted = isHighlighted
            label.attributedStringValue = text
        }
        super.viewWillDraw()
    }
}
