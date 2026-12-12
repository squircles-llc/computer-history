import AppKit

/// One cell of the search results grid: a thumbnail, the app or the interaction, and when it was seen.
final class SearchResultItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SearchResultItem")
    static let size = NSSize(width: SearchThumbnail.pointSize.width, height: SearchThumbnail.pointSize.height + 34)

    private let thumbnailView = NSImageView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private var thumbnailTask: Task<Void, Never>?

    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: Self.size))
        thumbnailView.imageScaling = .scaleAxesIndependently
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 8
        thumbnailView.layer?.cornerCurve = .continuous
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.borderWidth = 1
        thumbnailView.layer?.borderColor = NSColor.separatorColor.cgColor
        thumbnailView.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.25).cgColor
        thumbnailView.frame = NSRect(x: 0, y: 34, width: Self.size.width, height: SearchThumbnail.pointSize.height)
        iconView.frame = NSRect(x: 0, y: 6, width: 20, height: 20)
        nameLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.frame = NSRect(x: 26, y: 14, width: Self.size.width - 26, height: 14)
        dateLabel.font = .systemFont(ofSize: 9)
        dateLabel.textColor = .secondaryLabelColor
        dateLabel.frame = NSRect(x: 26, y: 2, width: Self.size.width - 26, height: 12)
        for subview in [thumbnailView, iconView, nameLabel, dateLabel] { view.addSubview(subview) }
    }

    /// - Parameter person: The person a message or call was with, when it was with one the
    ///   user's interactions know.
    func configure(with result: SearchResult, person: Person?, imageProvider: FrameImageProvider) {
        if let interaction = result.interaction?.value {
            // A message or call stands for the person it was with, badged with its app; with
            // several people, for none in particular.
            let people = interaction.counterparts
            iconView.image = PersonAvatar.image(
                picture: person?.card?.picture, name: person?.name ?? (people.count == 1 ? people[0].name : nil),
                badge: interaction.bundleID.map { AppCatalog.shared.icon(for: $0) }, side: iconView.frame.width
            )
        } else {
            iconView.image = result.frame.map { AppCatalog.shared.icon(for: $0.bundleID) }
        }
        nameLabel.stringValue = result.interaction?.value.title ?? result.nameMatch.map(Self.text(of:)) ?? result.frame?.appName ?? ""
        view.toolTip = result.nameMatch.flatMap { $0.name.isShared ? String(localized: "More than one person has this name.", comment: "The help tag of a search result about a person whose name another person also has.") : nil }
        dateLabel.stringValue = MomentFormatter().string(for: result.date)
        thumbnailTask?.cancel()
        guard let frame = result.frame else {
            // An interaction that this Mac did not record has no picture: what it is stands in for one.
            let symbol = result.interaction.map { InteractionSymbol.name(for: $0.value) }
            thumbnailView.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .regular))
            thumbnailView.imageScaling = .scaleNone
            thumbnailView.contentTintColor = .secondaryLabelColor
            return
        }
        thumbnailView.image = nil
        thumbnailView.imageScaling = .scaleAxesIndependently
        thumbnailView.contentTintColor = nil
        let scale = view.window?.backingScaleFactor ?? 2
        thumbnailTask = Task { [weak self] in
            guard let image = try? await imageProvider.image(for: frame), !Task.isCancelled,
                  let thumbnail = await SearchThumbnail.render(
                      frame: image, matches: result.matches, pictureBox: result.pictureBox, scale: scale
                  ),
                  !Task.isCancelled else { return }
            self?.thumbnailView.image = NSImage(cgImage: thumbnail, size: SearchThumbnail.pointSize)
        }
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
    }
}
