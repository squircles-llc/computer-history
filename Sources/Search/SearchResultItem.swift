import AppKit

/// One cell of the search results grid: a thumbnail, the app or the interaction, and when it was seen.
final class SearchResultItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SearchResultItem")

    private let tile = SearchResultTile(apps: .shared)
    var result: SearchResult? { tile.result }
    var thumbnailState: SearchResultTile.ThumbnailState? { tile.thumbnailState }
    var displayName: String? {
        get { tile.displayName }
        set { tile.displayName = newValue }
    }

    /// Whether the selection is drawn as that of the view with the keyboard focus: the
    /// results' grid sets it while it is the first responder.
    var isEmphasized = false { didSet { updateSelection() } }
    override var isSelected: Bool { didSet { updateSelection() } }
    private static let selectionWidth: CGFloat = 3

    override func loadView() {
        tile.onAppearanceChange = { [weak self] in self?.updateSelection() }
        tile.onLayout = { [weak self] in self?.updateSelection() }
        tile.onHoverChange = { [weak self] in self?.isHovered = $0 }
        view = tile
        updateSelection()
    }

    /// The grid reads its pictures from the library. The tile draws the result even
    /// when there is no recorded frame for the interaction.
    func configure(with result: SearchResult, person: Person?, namesWindow: Bool = false, displayName: String? = nil, imageProvider: FrameImageProvider) {
        tile.configure(with: result, person: person, namesWindow: namesWindow, displayName: displayName, formatter: MomentFormatter()) {
            try await imageProvider.image(for: $0)
        }
    }

    func thumbnailSettled() async { await tile.thumbnailSettled() }

    /// Whether the pointer is over the result.
    var isHovered = false { didSet { updateSelection() } }
    /// Whether the result is being clicked: the button is down on it.
    var isPressed = false { didSet { updateSelection() } }

    /// The line inside the selection's, in the colour of the content behind text, so that the
    /// selection shows on a bright picture and on a dark one alike.
    private let innerRing = CALayer()
    /// A tint over the picture while the pointer is over it, darker while it is pressed, as a
    /// control shows its hover and pressed states.
    private let stateTint = CALayer()

    /// The selection surrounds the thumbnail in the accent colour while the grid has the
    /// keyboard, in the unemphasized selection colour otherwise.
    private func updateSelection() {
        guard isViewLoaded, let layer = tile.thumbnailView.layer else { return }
        if innerRing.superlayer == nil {
            for sublayer in [stateTint, innerRing] {
                sublayer.cornerCurve = .continuous
                sublayer.zPosition = 1
                layer.addSublayer(sublayer)
            }
            stateTint.cornerRadius = layer.cornerRadius
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bounds = layer.bounds
        stateTint.frame = bounds
        innerRing.frame = bounds.isEmpty ? .zero : bounds.insetBy(dx: Self.selectionWidth, dy: Self.selectionWidth)
        innerRing.cornerRadius = max(layer.cornerRadius - Self.selectionWidth, 0)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelected {
                layer.borderWidth = Self.selectionWidth
                layer.borderColor = (isEmphasized ? NSColor.controlAccentColor : NSColor.unemphasizedSelectedContentBackgroundColor).cgColor
                innerRing.borderWidth = 1
                innerRing.borderColor = NSColor.textBackgroundColor.withAlphaComponent(0.85).cgColor
            } else {
                tile.showHairline()
                innerRing.borderWidth = 0
            }
            let tint = isPressed ? 0.18 : isHovered ? 0.08 : 0
            stateTint.backgroundColor = NSColor.labelColor.withAlphaComponent(tint).cgColor
        }
        CATransaction.commit()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        tile.prepareForReuse()
        isEmphasized = false
        isHovered = false
        isPressed = false
    }
}
