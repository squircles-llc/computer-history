import AppKit

/// The grid of search results. Selecting a result only selects it: Return or Enter opens the
/// selected result, and so does a click. Up Arrow from a result in the first row gives the
/// keyboard back to the search field; the other arrow keys move the selection as the
/// collection view moves it.
final class SearchResultsGrid: NSCollectionView, NSGestureRecognizerDelegate {
    /// Called to open the result at this place of the grid.
    var onOpen: ((IndexPath) -> Void)?
    /// Called when Up Arrow is pressed on a result in the first row.
    var onLeaveUpward: (() -> Void)?
    /// Whether the pointer is over the grid, where a result must not move under it.
    private(set) var isPointerInside = false
    /// Called when the pointer leaves the grid.
    var onPointerExit: (() -> Void)?

    /// Follows the pointer over the whole grid, whatever its size, so it is added once.
    private lazy var pointerArea: NSTrackingArea = {
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        return area
    }()

    // The area follows the visible part, so it is added once, as the view enters a window:
    // AppKit asks for tracking areas again only once the pointer moves, and a view the
    // pointer already rests over must know it at once.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            _ = pointerArea
            _ = resultPress
        } else {
            cancelPress()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        cancelPress()
    }

    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === pointerArea else { return super.mouseEntered(with: event) }
        pointerDidEnter()
    }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === pointerArea else { return super.mouseExited(with: event) }
        pointerDidExit()
    }

    func pointerDidEnter() { isPointerInside = true }

    func pointerDidExit() {
        isPointerInside = false
        onPointerExit?()
    }

    override func keyDown(with event: NSEvent) {
        let selected = selectionIndexPaths.sorted().first
        switch event.specialKey {
        case .carriageReturn?, .enter?, .newline?:
            guard let selected else { return super.keyDown(with: event) }
            onOpen?(selected)
        case .upArrow? where selected.map(isInFirstRow) ?? true:
            onLeaveUpward?()
        default:
            super.keyDown(with: event)
        }
    }

    // A collection view turns off its own gesture handling when a subclass overrides
    // the mouse methods. Observe the press alongside the grid's selection gestures.
    private lazy var resultPress: NSPressGestureRecognizer = {
        let press = NSPressGestureRecognizer(target: self, action: #selector(trackPress))
        press.minimumPressDuration = 0
        press.delaysPrimaryMouseButtonEvents = false
        press.delegate = self
        addGestureRecognizer(press)
        return press
    }()

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool {
        gestureRecognizer === resultPress
    }

    /// The item and result at the start of a click. A new query can put a different
    /// result at the same place while the button is down.
    private struct Press {
        weak var item: SearchResultItem?
        let path: IndexPath
        let id: SearchResult.ID
    }

    private var pressed: Press? {
        didSet {
            oldValue?.item?.isPressed = false
            pressed?.item?.isPressed = true
        }
    }

    /// Closing the overlay can interrupt a press without removing the grid from its window.
    func cancelPress() { pressed = nil }

    @objc private func trackPress(_ press: NSPressGestureRecognizer) {
        updatePress(press.state, at: press.location(in: self))
    }

    /// A click opens only the result the button went down on.
    func updatePress(_ state: NSGestureRecognizer.State, at point: NSPoint) {
        let path = visibleRect.contains(point) ? indexPathForItem(at: point) : nil
        switch state {
        case .began:
            guard let path, let item = item(at: path) as? SearchResultItem, let id = item.result?.id else {
                return cancelPress()
            }
            pressed = Press(item: item, path: path, id: id)
        case .changed:
            guard let pressed, let item = pressed.item, item.result?.id == pressed.id else { return }
            let inside = path == pressed.path
            if item.isPressed != inside { item.isPressed = inside }
        case .ended:
            let start = pressed
            pressed = nil
            guard let start, path == start.path,
                  (item(at: start.path) as? SearchResultItem)?.result?.id == start.id else { return }
            onOpen?(start.path)
        case .cancelled, .failed:
            cancelPress()
        default:
            break
        }
    }

    /// Whether no result stands above the one at `indexPath`: the first section's first row,
    /// or the second's when the first is empty.
    private func isInFirstRow(_ indexPath: IndexPath) -> Bool {
        guard let frame = layoutAttributesForItem(at: indexPath)?.frame else { return true }
        let first = (0..<numberOfSections).lazy.compactMap { section in
            self.numberOfItems(inSection: section) > 0 ? self.layoutAttributesForItem(at: IndexPath(item: 0, section: section))?.frame : nil
        }.first
        return first.map { frame.minY <= $0.minY } ?? true
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { updateEmphasis(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { updateEmphasis(false) }
        return resigned
    }

    /// Whether the grid has the keyboard, for the results it makes later.
    private(set) var isEmphasized = false

    private func updateEmphasis(_ emphasized: Bool) {
        isEmphasized = emphasized
        for item in visibleItems() { (item as? SearchResultItem)?.isEmphasized = emphasized }
    }
}
