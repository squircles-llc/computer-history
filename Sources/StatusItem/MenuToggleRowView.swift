import AppKit

/// A menu row that turns something on and off, as the rows of the system's menu bar menus do:
/// a click anywhere on the row, or Return or Space while the row is selected, sends the row's
/// action, and the menu stays open so that the row and the rows it affects change in place.
///
/// AppKit draws no selection behind a view of a menu item, so the row draws its own: the shape
/// of the menu's selection in a grey fill, under text that keeps its colours. A row that shows
/// its selection only for the keyboard (a header) shows nothing while the pointer is over it.
class MenuToggleRowView: NSView {
    /// Where AppKit places the selection of a menu item: inset from the menu's edges, with
    /// continuous corners of this radius. Measured from AppKit's own selection, which no API
    /// gives.
    static let selectionInset: CGFloat = 5
    static let selectionCornerRadius: CGFloat = 7

    weak var target: AnyObject?
    var action: Selector?
    /// Whether the pointer over the row shows its selection; the keyboard's always does.
    private let highlightsOnHover: Bool
    /// AppKit drops the item's highlight on mouse-up even when the menu stays open.
    /// Keep the pointer's selection until it leaves the row or another item is chosen.
    private var pointerInside = false
    private var isHighlighted = false
    private var isSelectedByKeyboard = false
    private let selection = CALayer()

    init(height: CGFloat, highlightsOnHover: Bool, target: AnyObject?, action: Selector?) {
        self.highlightsOnHover = highlightsOnHover
        self.target = target
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: height))
        autoresizingMask = .width
        wantsLayer = true
        selection.cornerRadius = Self.selectionCornerRadius
        selection.cornerCurve = .continuous
        selection.isHidden = true
        layer?.addSublayer(selection)
        if highlightsOnHover {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways], owner: self))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Whether the row can be chosen: its menu item's own setting.
    var isEnabled: Bool { enclosingMenuItem?.isEnabled ?? true }

    /// Whether the row shows its selection now.
    var showsSelection: Bool { isEnabled && (highlightsOnHover ? (isHighlighted || pointerInside) : isHighlighted && isSelectedByKeyboard) }

    override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        updateSelection()
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
    }

    func clearHover() {
        guard pointerInside else { return }
        pointerInside = false
        updateSelection()
    }

    /// Gives the row the width its content needs. The menu stretches its rows to its own
    /// width while it is open; an open row is not made narrower than that.
    func setContentWidth(_ width: CGFloat) {
        let isShown = window?.isVisible == true
        setFrameSize(NSSize(width: isShown ? max(width, frame.width) : width, height: frame.height))
    }

    /// Sends the row's action. The menu stays open and the row changes in place.
    func toggle() {
        guard isEnabled, let action else { return }
        NSApp.sendAction(action, to: target, from: self)
    }

    // The menu gives a view of an item its mouse events. While the item is selected, the menu
    // acts on the keys it uses (the arrow keys, Escape) and then gives every key to its window's
    // first responder: the row takes first responder so that Return and Space reach it. Taken
    // by the row, neither a click nor a key closes the menu.
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        pointerInside = highlightsOnHover
        toggle()
    }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\r", "\u{3}", " ": toggle() // Return, Enter, Space
        // The menu has already acted on the other keys; passed on, they would end at the
        // window, which beeps.
        default: break
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        toggle()
        return true
    }

    /// AppKit has the view drawn again when its item's selection changes.
    override func viewWillDraw() {
        let isHighlighted = enclosingMenuItem?.isHighlighted == true
        if isHighlighted != self.isHighlighted {
            self.isHighlighted = isHighlighted
            // The event that moved the selection says what moved it: the row is drawn after the
            // key is handled, by which time its release can be the current event.
            if isHighlighted { isSelectedByKeyboard = [.keyDown, .keyUp].contains(NSApp.currentEvent?.type) }
        }
        updateSelection()
        super.viewWillDraw()
    }

    override func layout() {
        super.layout()
        updateSelection()
    }

    private func updateSelection() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The view spans the menu's width, as AppKit's selection is measured from.
        selection.frame = bounds.insetBy(dx: Self.selectionInset, dy: 0)
        selection.isHidden = !showsSelection
        // The fill Apple gives medium-size shapes.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selection.backgroundColor = NSColor.secondarySystemFill.cgColor
        }
        CATransaction.commit()
    }
}
