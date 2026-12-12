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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self && area.userInfo?["grid"] != nil { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: ["grid": true]))
    }

    override func mouseEntered(with event: NSEvent) {
        guard (event.trackingArea?.userInfo?["grid"]) != nil else { return super.mouseEntered(with: event) }
        pointerDidEnter()
    }

    override func mouseExited(with event: NSEvent) {
        guard (event.trackingArea?.userInfo?["grid"]) != nil else { return super.mouseExited(with: event) }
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
        // Pressed while the button is down: the collection view tracks the click until it is up.
        let pressed = clicked.flatMap { item(at: $0) as? SearchResultItem }
        pressed?.isPressed = true
        super.mouseDown(with: event)
        pressed?.isPressed = false
        // The collection view selects the result clicked; one outside every result, or a
        // drag that ends elsewhere, opens nothing.
        if let clicked, selectionIndexPaths.contains(clicked) { onOpen?(clicked) }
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
