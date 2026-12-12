import AppKit

/// A picture and the caption under it, shared by the results grid and the example in Settings.
/// Only a grid item supplies handlers for selection and hover.
final class SearchResultTile: NSView {
    private static let iconSide: CGFloat = 20

    let thumbnailView = NSImageView()
    let iconView = NSImageView()
    let nameLabel = NSTextField(labelWithString: "")
    let dateLabel = NSTextField(labelWithString: "")
    /// Why the result was found, on a line of its own under the time; empty where the picture
    /// shows why.
    let reasonLabel = NSTextField(labelWithString: "")
    /// Said in the tile, under the symbol of a message or call that this Mac did not record.
    let unrecordedNote = NSTextField(labelWithString: String(localized: "Not recorded on this Mac", comment: "In the place of the picture of a search result that is a message or call the system reported but this Mac did not record, under its symbol: there is no picture to open."))

    override init(frame: NSRect) {
        super.init(frame: frame)
        thumbnailView.imageScaling = .scaleAxesIndependently
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 8
        thumbnailView.layer?.cornerCurve = .continuous
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.25).cgColor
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
        unrecordedNote.font = .systemFont(ofSize: 10)
        unrecordedNote.textColor = .secondaryLabelColor
        unrecordedNote.alignment = .center
        unrecordedNote.lineBreakMode = .byTruncatingTail
        unrecordedNote.isHidden = true
        for subview in [thumbnailView, unrecordedNote, iconView, nameLabel, dateLabel, reasonLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        for label in [nameLabel, dateLabel, reasonLabel, unrecordedNote] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        NSLayoutConstraint.activate([
            thumbnailView.topAnchor.constraint(equalTo: topAnchor),
            thumbnailView.leadingAnchor.constraint(equalTo: leadingAnchor),
            thumbnailView.trailingAnchor.constraint(equalTo: trailingAnchor),
            thumbnailView.heightAnchor.constraint(equalToConstant: SearchThumbnail.pointSize.height),
            // Under the symbol, which stands in the middle of the tile.
            unrecordedNote.centerXAnchor.constraint(equalTo: thumbnailView.centerXAnchor),
            unrecordedNote.leadingAnchor.constraint(greaterThanOrEqualTo: thumbnailView.leadingAnchor, constant: 6),
            unrecordedNote.topAnchor.constraint(equalTo: thumbnailView.centerYAnchor, constant: 20),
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

    func showPerson(_ person: Person?, in interaction: InteractionValue, apps: AppCatalog) {
        // A message or call stands for the person it was with, badged with its app; with
        // several people, for none in particular.
        let people = interaction.counterparts
        iconView.image = PersonAvatar.image(
            picture: person?.card?.picture, name: person?.name ?? (people.count == 1 ? people[0].name : nil),
            badge: interaction.bundleID.map { apps.icon(for: $0) }, side: Self.iconSide
        )
        iconView.setAccessibilityLabel(interaction.bundleID.map { apps.name(for: $0) })
    }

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
        if window != nil, onHoverChange != nil { _ = hoverArea }
    }

    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
}
