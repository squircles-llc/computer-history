import AppKit

/// A picture and the caption under it, shared by the results grid and the example in Settings.
/// Only a grid item supplies handlers for selection and hover.
final class SearchResultTile: NSView {
    typealias ReadImage = @MainActor (FrameReference) async throws -> CGImage?

    static let size = NSSize(width: SearchThumbnail.pointSize.width, height: SearchThumbnail.pointSize.height + 54)
    private static let iconSide: CGFloat = 20

    // In a thumbnail or above a caption, lay out the full image. The default
    // alignment rectangle of a symbol fits it to the height of a line of text.
    private final class ThumbnailView: NSImageView {
        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    }

    let thumbnailView: NSImageView = ThumbnailView()
    let iconView = NSImageView()
    let nameLabel = NSTextField(labelWithString: "")
    let dateLabel = NSTextField(labelWithString: "")
    /// Why the result was found, on a line of its own under the time; empty where the picture
    /// shows why.
    let reasonLabel = NSTextField(labelWithString: "")
    private var placeholder: (stack: NSStackView, symbol: NSImageView, note: NSTextField)?

    /// The visible caption for the spoken description of the example in Settings.
    var unrecordedNote: String? {
        guard let placeholder, !placeholder.stack.isHidden else { return nil }
        return placeholder.note.stringValue
    }

    private let apps: AppCatalog

    init(apps: AppCatalog) {
        self.apps = apps
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        thumbnailView.imageScaling = .scaleAxesIndependently
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 8
        thumbnailView.layer?.cornerCurve = .continuous
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.25).cgColor
        showHairline()
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        for label in [nameLabel, dateLabel, reasonLabel] {
            if label !== nameLabel {
                label.font = .systemFont(ofSize: 11)
                label.textColor = .secondaryLabelColor
            }
            // A line cut short shows itself whole under the pointer, as Finder's names do.
            label.lineBreakMode = .byTruncatingTail
            label.allowsExpansionToolTips = true
        }
        for subview in [thumbnailView, iconView, nameLabel, dateLabel, reasonLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        for label in [nameLabel, dateLabel, reasonLabel] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        NSLayoutConstraint.activate([
            thumbnailView.topAnchor.constraint(equalTo: topAnchor),
            thumbnailView.leadingAnchor.constraint(equalTo: leadingAnchor),
            thumbnailView.trailingAnchor.constraint(equalTo: trailingAnchor),
            thumbnailView.heightAnchor.constraint(equalToConstant: SearchThumbnail.pointSize.height),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconSide),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconSide),
            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            nameLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -30),
            nameLabel.heightAnchor.constraint(equalToConstant: 16),
            dateLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            dateLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            dateLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            dateLabel.heightAnchor.constraint(equalToConstant: 14),
            reasonLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            reasonLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            reasonLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            reasonLabel.heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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

    private(set) var result: SearchResult?

    /// - Parameter person: The contact that matches the interaction, when known.
    /// - Parameter image: Reads the recorded frame, or supplies an illustration for Settings.
    /// - Parameter namesWindow: Whether the name line gives the window's title, where other
    ///   results are of the same app and its name would not tell them apart.
    /// - Parameter displayName: The display the moment was recorded on, when it is not the
    ///   overlay's.
    func configure(
        with result: SearchResult, person: Person?, namesWindow: Bool = false, displayName: String? = nil,
        formatter: MomentFormatter, image readImage: @escaping ReadImage
    ) {
        let previous = self.result
        self.result = result
        self.displayName = displayName
        let title = result.frame?.windowTitle.flatMap { $0.isEmpty ? nil : $0 }
        // Without a picture, the app of what was found names the moment.
        let bareApp = result.frame == nil ? result.bundleID ?? result.playbackBundleID : nil
        // What was said is not of the app in front, so nothing is missing when it names none.
        let noApp: String? = if case .marker = result.id { Self.unknownApp } else { nil }
        nameLabel.stringValue = result.interaction?.value.titleWithGroup ?? result.nameMatch.map(Self.text(of:))
            ?? (namesWindow ? title : nil) ?? result.frame.map(appName(of:)) ?? bareApp.map(apps.name(for:)) ?? noApp ?? ""
        if let interaction = result.interaction?.value {
            showPerson(person, in: interaction)
        } else {
            iconView.image = result.frame.flatMap { appIcon(of: $0) } ?? bareApp.map(apps.icon(for:))
            iconView.setAccessibilityLabel(result.frame.map(appName(of:)) ?? bareApp.map(apps.name(for:)))
        }
        toolTip = result.nameMatch.flatMap { $0.name.isShared ? String(localized: "More than one person has this name.", comment: "The help tag of a search result about a person whose name another person also has.") : nil }
        dateLabel.stringValue = formatter.string(for: result.date)
        // The same picture with the same marks is not drawn again, for a result given anew.
        if let frame = result.frame, previous?.frame?.id == frame.id, previous?.matches == result.matches,
           previous?.pictureBox == result.pictureBox, thumbnailState != nil { return }
        thumbnailTask?.cancel()
        thumbnailTask = nil
        thumbnailView.image = nil
        guard let frame = result.frame else {
            showPlaceholder(for: result)
            thumbnailState = nil
            return
        }
        placeholder?.stack.isHidden = true
        thumbnailState = .loading
        let scale = window?.backingScaleFactor ?? 2
        thumbnailTask = Task { [weak self] in
            let image = try? await readImage(frame)
            guard !Task.isCancelled else { return }
            let thumbnail = if let image {
                await SearchThumbnail.render(frame: image, matches: result.matches, pictureBox: result.pictureBox, scale: scale)
            } else {
                nil as CGImage?
            }
            guard !Task.isCancelled else { return }
            self?.showThumbnail(thumbnail)
        }
    }

    private static var notRecorded: String {
        String(localized: "Not recorded on this Mac", comment: "In the place of the picture of a search result that is a message or call the system reported but this Mac did not record, under its symbol: there is no picture to open.")
    }

    static var pictureNotAvailable: String {
        String(localized: "Picture Not Available", comment: "In the place of the picture of a search result whose moment has no recorded picture, and what VoiceOver says when the picture could not be read.")
    }

    /// Keep the stack just below center as a unit, even when a translation wraps.
    private func showPlaceholder(for result: SearchResult) {
        if placeholder == nil {
            let inset: CGFloat = 6
            let symbol = ThumbnailView()
            symbol.imageScaling = .scaleNone
            symbol.contentTintColor = .secondaryLabelColor
            symbol.setAccessibilityElement(false)
            let note = NSTextField(wrappingLabelWithString: "")
            note.font = .systemFont(ofSize: 10)
            note.textColor = .secondaryLabelColor
            note.alignment = .center
            note.maximumNumberOfLines = 3
            note.cell?.truncatesLastVisibleLine = true
            note.preferredMaxLayoutWidth = SearchThumbnail.pointSize.width - 2 * inset
            let stack = NSStackView(views: [symbol, note])
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 4
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack, positioned: .above, relativeTo: thumbnailView)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: thumbnailView.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: thumbnailView.centerYAnchor, constant: 2),
                stack.widthAnchor.constraint(lessThanOrEqualTo: thumbnailView.widthAnchor, constant: -2 * inset),
                stack.heightAnchor.constraint(lessThanOrEqualTo: thumbnailView.heightAnchor, constant: -2 * inset),
            ])
            placeholder = (stack, symbol, note)
        }
        // A message or call has the symbol of its kind; anything else that of why it was found.
        let name = result.interaction.map { InteractionSymbol.name(for: $0.value) }
            ?? result.reasons.first.map(SearchResultReason.symbolName(of:)) ?? "macwindow"
        placeholder?.symbol.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .regular))
        placeholder?.note.stringValue = result.interaction == nil ? Self.pictureNotAvailable : Self.notRecorded
        placeholder?.stack.isHidden = false
    }

    private func showThumbnail(_ image: CGImage?) {
        if let image {
            thumbnailView.image = NSImage(cgImage: image, size: SearchThumbnail.pointSize)
            thumbnailView.imageScaling = .scaleAxesIndependently
            thumbnailView.contentTintColor = nil
            thumbnailState = .shown
        } else {
            thumbnailView.image = NSImage(
                systemSymbolName: "photo.badge.exclamationmark",
                accessibilityDescription: Self.pictureNotAvailable
            )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .regular))
            thumbnailView.imageScaling = .scaleNone
            thumbnailView.contentTintColor = .secondaryLabelColor
            thumbnailState = .missing
        }
    }

    /// Returns once the thumbnail being read is shown, or has been given up.
    func thumbnailSettled() async { await thumbnailTask?.value }

    /// The name of the app a moment was recorded in: as `AppCatalog` names it, else the name its
    /// windows were recorded under, else that it is not known.
    private func appName(of frame: FrameReference) -> String {
        if !frame.bundleID.isEmpty { return apps.name(for: frame.bundleID) }
        if !frame.appName.isEmpty { return frame.appName }
        return Self.unknownApp
    }

    private static var unknownApp: String {
        String(localized: "Unknown App", comment: "The name under a search result whose moment has no app recorded in front.")
    }

    private func appIcon(of frame: FrameReference) -> NSImage? {
        guard frame.bundleID.isEmpty else { return apps.icon(for: frame.bundleID) }
        return NSImage(systemSymbolName: "questionmark.app.dashed", accessibilityDescription: nil)
    }

    /// What says that a result was found by a name and where the name stood, in the words
    /// of Finder's search field ("Name matches:", "Content contains:"). It names the text
    /// that matched and no person: two people can have one name.
    private static func text(of match: NameMatch) -> String {
        switch match.place {
        case .windowTitle: String(localized: "Window title matches: \(match.name.name)", comment: "A search result found by a person's name in a window's title. The placeholder is the name.")
        case .text: String(localized: "Text contains: \(match.name.name)", comment: "A search result found by a person's name in the text of the screen. The placeholder is the name.")
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        result = nil
        thumbnailState = nil
        thumbnailView.image = nil
        placeholder?.stack.isHidden = true
    }

    private func showPerson(_ person: Person?, in interaction: InteractionValue) {
        // A message or call stands for the person it was with, badged with its app; with
        // several people, for none in particular.
        let people = interaction.counterparts
        iconView.image = PersonAvatar.image(
            picture: person?.card?.picture, name: person?.name ?? (people.count == 1 ? people[0].name : nil),
            badge: interaction.bundleID.map { apps.icon(for: $0) }, side: Self.iconSide
        )
        iconView.setAccessibilityLabel(interaction.bundleID.map { apps.name(for: $0) })
    }

    /// Every unselected result has the same edge, including a tile outside the grid.
    func showHairline() {
        thumbnailView.layer?.borderWidth = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            thumbnailView.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    var onAppearanceChange: (() -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    var onLayout: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let onAppearanceChange { onAppearanceChange() } else { showHairline() }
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
        if window != nil, onHoverChange != nil { _ = hoverArea }
    }

    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
}
