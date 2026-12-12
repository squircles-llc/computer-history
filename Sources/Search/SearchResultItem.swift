import AppKit

/// One cell of the search results grid: a thumbnail, the app or the interaction, and when it was seen.
final class SearchResultItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SearchResultItem")
    static let size = NSSize(width: SearchThumbnail.pointSize.width, height: SearchThumbnail.pointSize.height + 54)

    private let tile = SearchResultTile(frame: NSRect(origin: .zero, size: SearchResultItem.size))
    private var thumbnailTask: Task<Void, Never>?

    /// What the thumbnail of a recorded moment shows.
    enum ThumbnailState: Equatable {
        /// The picture is being read: the tile is empty.
        case loading
        /// The picture could not be read: the tile says so with a symbol.
        case missing
        case shown
    }
    /// What the thumbnail shows; `nil` for an interaction this Mac did not record, which has a
    /// symbol of what it is in place of a picture.
    private(set) var thumbnailState: ThumbnailState?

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

    /// - Parameter person: The person a message or call was with, when it was with one the
    ///   user's interactions know.
    /// The display the result's moment was recorded on, named, when it is not the display the
    /// overlay is on; `nil` otherwise.
    var displayName: String? {
        didSet { updateReason() }
    }

    /// The line under the time: why the result was found, and the display it is on when that
    /// is another one, as facts side by side.
    private func updateReason() {
        guard let result else { return }
        var facts = result.reasons.map(SearchResultReason.text(of:))
        if let displayName {
            facts.append(String(localized: "result.onDisplay", defaultValue: "On \(displayName)", comment: "Under a search result: the display its moment was recorded on, by the name the system gives it, when that is not the display the timeline is shown on."))
        }
        tile.reasonLabel.stringValue = facts.isEmpty ? "" : LocalizedText.facts(facts)
    }

    /// The result shown, whose name line `namesWindow` chooses.
    private(set) var result: SearchResult?
    /// Whether the name line gives the window's title, when the result has one, rather than
    /// the app's name, which the icon still shows.
    var namesWindow = false {
        didSet { updateName() }
    }

    private func updateName() {
        guard let result else { return }
        let title = result.frame?.windowTitle.flatMap { $0.isEmpty ? nil : $0 }
        tile.nameLabel.stringValue = result.interaction?.value.titleWithGroup ?? result.nameMatch.map(Self.text(of:))
            ?? (namesWindow ? title : nil) ?? result.frame.map(Self.appName(of:)) ?? ""
    }

    /// - Parameter namesWindow: Whether the name line gives the window's title, where other
    ///   results are of the same app and its name would not tell them apart.
    /// - Parameter displayName: The display the moment was recorded on, when it is not the
    ///   overlay's.
    func configure(with result: SearchResult, person: Person?, namesWindow: Bool = false, displayName: String? = nil, imageProvider: FrameImageProvider) {
        let previous = self.result
        self.result = result
        self.namesWindow = namesWindow
        self.displayName = displayName
        if let interaction = result.interaction?.value {
            tile.showPerson(person, in: interaction, apps: .shared)
        } else {
            tile.iconView.image = result.frame.flatMap { Self.appIcon(of: $0) }
            tile.iconView.setAccessibilityLabel(result.frame.map(Self.appName(of:)))
        }
        view.toolTip = result.nameMatch.flatMap { $0.name.isShared ? String(localized: "More than one person has this name.", comment: "The help tag of a search result about a person whose name another person also has.") : nil }
        tile.dateLabel.stringValue = MomentFormatter().string(for: result.date)
        // Why it was found, where the picture does not mark the words.
        updateReason()
        // The same picture with the same marks is not drawn again, for a result given anew.
        if let frame = result.frame, previous?.frame?.id == frame.id, previous?.matches == result.matches,
           previous?.pictureBox == result.pictureBox, thumbnailState != nil { return }
        thumbnailTask?.cancel()
        tile.unrecordedNote.isHidden = result.frame != nil
        guard let frame = result.frame else {
            // An interaction that this Mac did not record has no picture: what it is stands in for one.
            let symbol = result.interaction.map { InteractionSymbol.name(for: $0.value) }
            tile.thumbnailView.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .regular))
            tile.thumbnailView.imageScaling = .scaleNone
            tile.thumbnailView.contentTintColor = .secondaryLabelColor
            thumbnailState = nil
            return
        }
        showThumbnail(.loading)
        let scale = view.window?.backingScaleFactor ?? 2
        thumbnailTask = Task { [weak self] in
            let image = try? await imageProvider.image(for: frame)
            guard !Task.isCancelled else { return }
            let thumbnail = if let image {
                await SearchThumbnail.render(frame: image, matches: result.matches, pictureBox: result.pictureBox, scale: scale)
            } else {
                nil as CGImage?
            }
            guard !Task.isCancelled else { return }
            self?.showThumbnail(thumbnail.map { .shown(NSImage(cgImage: $0, size: SearchThumbnail.pointSize)) } ?? .missing)
        }
    }

    /// What the thumbnail of a recorded moment is given to show.
    private enum Thumbnail {
        case loading, missing
        case shown(NSImage)
    }

    private func showThumbnail(_ thumbnail: Thumbnail) {
        switch thumbnail {
        case .loading:
            tile.thumbnailView.image = nil
            thumbnailState = .loading
        case .missing:
            tile.thumbnailView.image = NSImage(
                systemSymbolName: "photo.badge.exclamationmark",
                accessibilityDescription: String(localized: "Picture Not Available", comment: "What VoiceOver says of a search result's thumbnail when the recorded picture could not be read.")
            )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .regular))
            tile.thumbnailView.imageScaling = .scaleNone
            tile.thumbnailView.contentTintColor = .secondaryLabelColor
            thumbnailState = .missing
        case .shown(let image):
            tile.thumbnailView.image = image
            tile.thumbnailView.imageScaling = .scaleAxesIndependently
            tile.thumbnailView.contentTintColor = nil
            thumbnailState = .shown
        }
    }

    /// Returns once the thumbnail being read is shown, or has been given up.
    func thumbnailSettled() async { await thumbnailTask?.value }

    /// The name of the app a moment was recorded in: as `AppCatalog` names it, else the name its
    /// windows were recorded under, else that it is not known.
    static func appName(of frame: FrameReference) -> String {
        if !frame.bundleID.isEmpty { return AppCatalog.shared.name(for: frame.bundleID) }
        if !frame.appName.isEmpty { return frame.appName }
        return String(localized: "Unknown App", comment: "The name under a search result whose moment has no app recorded in front.")
    }

    private static func appIcon(of frame: FrameReference) -> NSImage? {
        guard frame.bundleID.isEmpty else { return AppCatalog.shared.icon(for: frame.bundleID) }
        return NSImage(systemSymbolName: "questionmark.app.dashed", accessibilityDescription: nil)
    }

    /// The selection is drawn around the thumbnail, as Photos draws a selected photo: in the
    /// accent colour while the grid has the keyboard, in the unemphasized selection colour
    /// otherwise. An unselected thumbnail has a hairline.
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
        innerRing.frame = bounds.insetBy(dx: Self.selectionWidth, dy: Self.selectionWidth)
        innerRing.cornerRadius = max(layer.cornerRadius - Self.selectionWidth, 0)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelected {
                layer.borderWidth = Self.selectionWidth
                layer.borderColor = (isEmphasized ? NSColor.controlAccentColor : NSColor.unemphasizedSelectedContentBackgroundColor).cgColor
                innerRing.borderWidth = 1
                innerRing.borderColor = NSColor.textBackgroundColor.withAlphaComponent(0.85).cgColor
            } else {
                layer.borderWidth = 1
                layer.borderColor = NSColor.separatorColor.cgColor
                innerRing.borderWidth = 0
            }
            let tint = isPressed ? 0.18 : isHovered ? 0.08 : 0
            stateTint.backgroundColor = NSColor.labelColor.withAlphaComponent(tint).cgColor
        }
        CATransaction.commit()
    }

    /// What says that a result was found by a name and where the name stood, in the words
    /// of Finder's search field ("Name matches:", "Content contains:"). It names the text
    /// that matched and no person: two people can have one name.
    static func text(of match: NameMatch) -> String {
        switch match.place {
        case .windowTitle: String(localized: "Window title matches: \(match.name.name)", comment: "A search result found by a person's name in a window's title. The placeholder is the name.")
        case .text: String(localized: "Text contains: \(match.name.name)", comment: "A search result found by a person's name in the text of the screen. The placeholder is the name.")
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
        result = nil
        isEmphasized = false
        isHovered = false
        isPressed = false
    }
}
