import AppKit

/// One cell of the search results grid: a thumbnail, the app or the interaction, and when it was seen.
final class SearchResultItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SearchResultItem")
    static let size = NSSize(width: SearchThumbnail.pointSize.width, height: SearchThumbnail.pointSize.height + 34)

    private static let iconSide: CGFloat = 20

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
        nameLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        dateLabel.font = .systemFont(ofSize: 9)
        dateLabel.textColor = .secondaryLabelColor
        // By leading and trailing edges, so that the icon comes first in a language written
        // from right to left too.
        for subview in [thumbnailView, iconView, nameLabel, dateLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        for label in [nameLabel, dateLabel] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        NSLayoutConstraint.activate([
            thumbnailView.topAnchor.constraint(equalTo: view.topAnchor),
            thumbnailView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            thumbnailView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            thumbnailView.heightAnchor.constraint(equalToConstant: SearchThumbnail.pointSize.height),
            iconView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            iconView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconSide),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconSide),
            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            nameLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
            nameLabel.heightAnchor.constraint(equalToConstant: 14),
            dateLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            dateLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dateLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -2),
            dateLabel.heightAnchor.constraint(equalToConstant: 12),
        ])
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
                badge: interaction.bundleID.map { AppCatalog.shared.icon(for: $0) }, side: Self.iconSide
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
