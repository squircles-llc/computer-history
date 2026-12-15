import AppKit
import os

/// The first row of the menu bar menu: the app's name, a line under it that says whether the
/// app is recording, and a switch at the trailing edge that turns recording on and off.
///
/// A click anywhere on the row turns the switch, as does Return or Space while the row is
/// selected, and the switch moves as it does when it is clicked itself; the pointer over the
/// row shows no selection.
final class StatusMenuHeaderView: MenuToggleRowView {
    /// The height AppKit gives a menu item with a subtitle, so that the header and the rows
    /// under it are the same height.
    static let height: CGFloat = 36
    /// Where AppKit places the title in a menu item without an image.
    static let margin: CGFloat = 14
    /// Where the menu's separators end, so that the switch ends with them, as the switch of
    /// the system's Wi‑Fi menu does.
    static let trailingMargin: CGFloat = 16

    let toggleSwitch = NSSwitch()
    private let label = NSTextField(labelWithString: "")
    private let title: String
    private var status = ""

    init(title: String, target: AnyObject, action: Selector) {
        self.title = title
        super.init(height: Self.height, highlightsOnHover: false, target: target, action: action)
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        // The size of the switch in the system's Wi‑Fi menu: 54 by 24 points.
        toggleSwitch.controlSize = .regular
        toggleSwitch.target = target
        toggleSwitch.action = action
        toggleSwitch.refusesFirstResponder = true
        for view in [label, toggleSwitch] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            toggleSwitch.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: Self.margin),
            toggleSwitch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.trailingMargin),
            toggleSwitch.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    /// Shows whether recording is on, and what the status line says.
    func update(isOn: Bool, status: String) {
        toggleSwitch.state = isOn ? .on : .off
        self.status = status
        label.attributedStringValue = text
        toggleSwitch.setAccessibilityLabel(title)
        toggleSwitch.setAccessibilityHelp(status)
        // The width the menu needs: the text, the switch and the margins.
        setContentWidth(Self.margin + label.intrinsicContentSize.width + Self.margin + toggleSwitch.intrinsicContentSize.width + Self.trailingMargin)
    }

    /// The title in the menu's font, bold as a header, and the status line under it in the
    /// menu's subtitle style: the menu's font at 11 points in the secondary colour.
    private var text: NSAttributedString {
        let text = NSMutableAttributedString(string: title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize), .foregroundColor: NSColor.labelColor,
        ])
        text.append(NSAttributedString(string: "\n" + status, attributes: [
            .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return text
    }

    /// Turns the switch as a click on it does, so that it moves to its new state and sends
    /// its action itself.
    override func toggle() {
        guard isEnabled else { return }
        toggleSwitch.performClick(nil)
    }

    /// The status line as shown; tests read it.
    var statusLine: String { status }

    // A control draws in the accent colour only in a window with the key appearance, and a
    // menu's window never becomes key: the switch would be grey. The menu's window takes the
    // key appearance, without becoming key, while the header is in it.
    private static let acquireKeyAppearance = NSSelectorFromString("acquireKeyAppearance")
    private static let resignKeyAppearance = NSSelectorFromString("resignKeyAppearance")
    private static let log = Logger(subsystem: "StatusItem", category: "StatusMenuHeaderView")

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window, window.responds(to: Self.resignKeyAppearance) { window.perform(Self.resignKeyAppearance) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        guard window.responds(to: Self.acquireKeyAppearance) else {
            Self.log.error("NSWindow has no acquireKeyAppearance; the menu's switch draws as in an inactive window")
            return
        }
        window.perform(Self.acquireKeyAppearance)
        MenuBarMenuAccent.keepSelection(in: window)
    }
}
