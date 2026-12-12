import AppKit

/// One cell of the search results grid: a thumbnail, the app or the interaction, and when it was seen.
final class SearchResultItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SearchResultItem")
    static let size = NSSize(width: SearchThumbnail.pointSize.width, height: SearchThumbnail.pointSize.height + 54)

    private static let iconSide: CGFloat = 20

    private let thumbnailView = NSImageView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    /// Why the result was found, on a line of its own under the time; empty where the picture
    /// shows why.
    private let reasonLabel = NSTextField(labelWithString: "")
    /// Said in the tile, under the symbol of a message or call that this Mac did not record.
    private let tileNote = NSTextField(labelWithString: String(localized: "Not recorded on this Mac", comment: "In the place of the picture of a search result that is a message or call the system reported but this Mac did not record, under its symbol: there is no picture to open."))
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
        let itemView = ItemView(frame: NSRect(origin: .zero, size: Self.size))
        itemView.onAppearanceChange = { [weak self] in self?.updateSelection() }
        itemView.onLayout = { [weak self] in self?.updateSelection() }
        itemView.onHoverChange = { [weak self] in self?.isHovered = $0 }
        view = itemView
        thumbnailView.imageScaling = .scaleAxesIndependently
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 8
        thumbnailView.layer?.cornerCurve = .continuous
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.25).cgColor
        updateSelection()
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        for label in [nameLabel, dateLabel, reasonLabel] {
            if label !== nameLabel {
                label.font = .systemFont(ofSize: 11)
                label.textColor = .secondaryLabelColor
            }
            // A line cut short shows itself whole under the pointer, as Finder's names do.
            label.lineBreakMode = .byTruncatingTail
            label.allowsExpansionToolTips = true
        }
        // By leading and trailing edges, so that the icon comes first in a language written
        // from right to left too.
        tileNote.font = .systemFont(ofSize: 10)
        tileNote.textColor = .secondaryLabelColor
        tileNote.alignment = .center
        tileNote.lineBreakMode = .byTruncatingTail
        tileNote.isHidden = true
        for subview in [thumbnailView, tileNote, iconView, nameLabel, dateLabel, reasonLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        for label in [nameLabel, dateLabel, reasonLabel, tileNote] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        NSLayoutConstraint.activate([
            thumbnailView.topAnchor.constraint(equalTo: view.topAnchor),
            thumbnailView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            thumbnailView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            thumbnailView.heightAnchor.constraint(equalToConstant: SearchThumbnail.pointSize.height),
            // Under the symbol, which stands in the middle of the tile.
            tileNote.centerXAnchor.constraint(equalTo: thumbnailView.centerXAnchor),
            tileNote.leadingAnchor.constraint(greaterThanOrEqualTo: thumbnailView.leadingAnchor, constant: 6),
            tileNote.topAnchor.constraint(equalTo: thumbnailView.centerYAnchor, constant: 20),
            iconView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconSide),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconSide),
            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            nameLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -30),
            nameLabel.heightAnchor.constraint(equalToConstant: 16),
            dateLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            dateLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dateLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            dateLabel.heightAnchor.constraint(equalToConstant: 14),
            reasonLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            reasonLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            reasonLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -2),
            reasonLabel.heightAnchor.constraint(equalToConstant: 14),
        ])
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
        reasonLabel.stringValue = facts.isEmpty ? "" : LocalizedText.facts(facts)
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
        nameLabel.stringValue = result.interaction?.value.titleWithGroup ?? result.nameMatch.map(Self.text(of:))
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
            // A message or call stands for the person it was with, badged with its app; with
            // several people, for none in particular.
            let people = interaction.counterparts
            iconView.image = PersonAvatar.image(
                picture: person?.card?.picture, name: person?.name ?? (people.count == 1 ? people[0].name : nil),
                badge: interaction.bundleID.map { AppCatalog.shared.icon(for: $0) }, side: Self.iconSide
            )
        } else {
            iconView.image = result.frame.flatMap { Self.appIcon(of: $0) }
        }
        // The app the icon shows: an interaction's own app, or the frame's.
        iconView.setAccessibilityLabel(result.interaction?.value.bundleID.map { AppCatalog.shared.name(for: $0) } ?? result.frame.map(Self.appName(of:)))
        view.toolTip = result.nameMatch.flatMap { $0.name.isShared ? String(localized: "More than one person has this name.", comment: "The help tag of a search result about a person whose name another person also has.") : nil }
        dateLabel.stringValue = MomentFormatter().string(for: result.date)
        // Why it was found, where the picture does not mark the words.
        updateReason()
        // The same picture with the same marks is not drawn again, for a result given anew.
        if let frame = result.frame, previous?.frame?.id == frame.id, previous?.matches == result.matches,
           previous?.pictureBox == result.pictureBox, thumbnailState != nil { return }
        thumbnailTask?.cancel()
        tileNote.isHidden = result.frame != nil
        guard let frame = result.frame else {
            // An interaction that this Mac did not record has no picture: what it is stands in for one.
            let symbol = result.interaction.map { InteractionSymbol.name(for: $0.value) }
            thumbnailView.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .regular))
            thumbnailView.imageScaling = .scaleNone
            thumbnailView.contentTintColor = .secondaryLabelColor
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
            thumbnailView.image = nil
            thumbnailState = .loading
        case .missing:
            thumbnailView.image = NSImage(
                systemSymbolName: "photo.badge.exclamationmark",
                accessibilityDescription: String(localized: "Picture Not Available", comment: "What VoiceOver says of a search result's thumbnail when the recorded picture could not be read.")
            )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .regular))
            thumbnailView.imageScaling = .scaleNone
            thumbnailView.contentTintColor = .secondaryLabelColor
            thumbnailState = .missing
        case .shown(let image):
            thumbnailView.image = image
            thumbnailView.imageScaling = .scaleAxesIndependently
            thumbnailView.contentTintColor = nil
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
        guard isViewLoaded, let layer = thumbnailView.layer else { return }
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

    /// The cell's view, which tells it when the appearance changes: a layer's colours are fixed
    /// when they are set, so the selection's are set again.
    private final class ItemView: NSView {
        var onAppearanceChange: (() -> Void)?
        var onHoverChange: ((Bool) -> Void)?
        var onLayout: (() -> Void)?
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            onAppearanceChange?()
        }

        override func layout() {
            super.layout()
            onLayout?()
        }

        /// Follows the pointer over the whole view, whatever its size, so it is added once.
        private lazy var hoverArea: NSTrackingArea = {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area)
            return area
        }()

        // The area follows the visible part, so it is added once, as the view enters a window:
        // AppKit asks for tracking areas again only once the pointer moves, and a view the
        // pointer already rests over must know it at once.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { _ = hoverArea }
        }

        override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
        override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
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
