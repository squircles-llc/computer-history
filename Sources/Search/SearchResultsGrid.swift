import AppKit

/// The grid of search results. Selecting a result only selects it: Return or Enter opens the
/// selected result, and so does a click. Up Arrow from a result in the first row gives the
/// keyboard back to the search field; the other arrow keys move the selection as the
/// collection view moves it.
final class SearchResultsGrid: NSCollectionView {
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
        if window != nil { _ = pointerArea }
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

    override func mouseDown(with event: NSEvent) {
        let clicked = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        // Pressed while the button is down.
        let pressed = clicked.flatMap { item(at: $0) as? SearchResultItem }
        pressed?.isPressed = true
        pressedItem = pressed
        pressedPath = clicked
        pressedResultID = pressed?.result?.id
        super.mouseDown(with: event)
        // Where the collection view tracks the click itself, the release it read is the
        // application's current event; an older one belongs to an earlier click.
        if let up = NSApp.currentEvent, up.type == .leftMouseUp, up !== lastRelease { release(at: up) }
    }

    /// The result the button went down on, until it is up.
    private var pressedPath: IndexPath?
    private weak var pressedItem: SearchResultItem?
    /// The result the button went down on: new results may stand at its place by the release.
    private var pressedResultID: SearchResult.ID?
    /// The release that ended the last click.
    private var lastRelease: NSEvent?

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        release(at: event)
    }

    /// A click opens the result it began and ended on; one outside every result, or a drag
    /// that ends elsewhere, opens nothing.
    private func release(at event: NSEvent) {
        lastRelease = event
        pressedItem?.isPressed = false
        pressedItem = nil
        guard let clicked = pressedPath else { return }
        pressedPath = nil
        guard indexPathForItem(at: convert(event.locationInWindow, from: nil)) == clicked,
              (item(at: clicked) as? SearchResultItem)?.result?.id == pressedResultID else { return }
        onOpen?(clicked)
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
