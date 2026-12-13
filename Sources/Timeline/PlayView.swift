import AppKit

/// What played, as the moment's info shows it, after Control Center's Now Playing: the
/// item's picture with rounded corners beside its title, its artist and album under the
/// title, and the app that played it with its icon. Where the app gave no picture, its icon
/// stands in the picture's place. It stands on a plate of the system's fill, as a module of
/// Control Center does, and VoiceOver reads it as one group named Now Playing.
final class PlayView: NSView {
    nonisolated static let artworkSide: CGFloat = 44
    static let padding: CGFloat = 8
    static let artworkRadius: CGFloat = 6
    /// Concentric with the picture's corners: the picture's radius and the padding.
    static let cornerRadius: CGFloat = artworkRadius + padding
    /// The space between the picture and the text.
    static let spacing: CGFloat = 10
    static let appIconSide: CGFloat = 14
    static let titleFont = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small) + 1, weight: .semibold)
    static let subtitleFont = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small) + 1)
    static let noteFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

    /// - Parameters:
    ///   - width: The width of the plate. The text wraps within what the picture leaves.
    ///   - apps: Where the app's icon comes from.
    ///   - pictures: Thumbnails shared by the plays in one popover.
    ///   - artwork: Reads a picture by its name when the thumbnail is missing.
    init(
        _ play: MomentDescription.Play, width: CGFloat, apps: AppCatalog, pictures: NSCache<NSString, CGImage> = PlayPictureView.makeCache(),
        artwork: @escaping (String) async -> Artwork?
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let plate = SettingsFillView(fill: .quaternarySystemFill, cornerRadius: Self.cornerRadius)
        plate.translatesAutoresizingMaskIntoConstraints = false
        addSubview(plate)

        let appIcon = apps.icon(for: play.bundleID)
        let textWidth = width - 2 * Self.padding - Self.artworkSide - Self.spacing
        /// A text of the play in at most two lines, cut at the end of the second and whole in
        /// its help tag: a title can be a sentence, and the plate stays a line of the info.
        func label(_ string: String, font: NSFont, color: NSColor, width: CGFloat) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: string)
            label.font = font
            label.textColor = color
            label.isSelectable = true
            label.maximumNumberOfLines = 2
            label.cell?.truncatesLastVisibleLine = true
            label.preferredMaxLayoutWidth = width
            if MomentInfoViewController.isCut(label, room: width) { label.toolTip = string }
            return label
        }
        var lines: [NSView] = [label(play.title ?? play.applicationName, font: Self.titleFont, color: .labelColor, width: textWidth)]
        if let subtitle = play.subtitle {
            lines.append(label(subtitle, font: Self.subtitleFont, color: .secondaryLabelColor, width: textWidth))
        }
        let icon = NSImageView(image: appIcon)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        // The app's icon belongs in one place: under the item when the picture loads,
        // in the picture's place when the app gave no picture that can be read.
        let picture = PlayPictureView(name: play.artwork, pictures: pictures, artwork: artwork, appIcon: appIcon) { [weak icon] in
            icon?.isHidden = true
        }
        picture.translatesAutoresizingMaskIntoConstraints = false
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        let name = play.title == nil ? nil : play.applicationName
        let facts = [name, play.note].compactMap { $0 }
        if !facts.isEmpty {
            let appSpacing: CGFloat = 4
            let app = label(
                LocalizedText.facts(facts), font: Self.noteFont, color: .secondaryLabelColor,
                width: textWidth - (icon.isHidden ? 0 : Self.appIconSide + appSpacing)
            )
            let appLine = NSStackView(views: [icon, app])
            appLine.spacing = appSpacing
            appLine.alignment = .top
            text.addArrangedSubview(appLine)
            if let last = lines.last { text.setCustomSpacing(4, after: last) }
        }
        // The picture stands by the middle of the text, as in Control Center, and the text by
        // the middle of the picture when it is the shorter.
        let row = NSStackView(views: [picture, text])
        row.alignment = .centerY
        row.spacing = Self.spacing
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            plate.leadingAnchor.constraint(equalTo: leadingAnchor), plate.trailingAnchor.constraint(equalTo: trailingAnchor),
            plate.topAnchor.constraint(equalTo: topAnchor), plate.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.padding),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.padding),
            row.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.padding),
            picture.widthAnchor.constraint(equalToConstant: Self.artworkSide), picture.heightAnchor.constraint(equalToConstant: Self.artworkSide),
            icon.widthAnchor.constraint(equalToConstant: Self.appIconSide), icon.heightAnchor.constraint(equalToConstant: Self.appIconSide),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "momentInfo.play", defaultValue: "Now Playing", comment: "What VoiceOver says of what played on the Mac at a moment, in the moment's info, before its title, artist, album and app. The name macOS gives what plays in Control Center."))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
