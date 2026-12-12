import AppKit

/// Illustrations built when a pane opens. Their only inputs are fixed examples, the
/// installed apps' artwork, the interface language and the display's motion preference.
final class SettingsExamples {
    private let apps: AppCatalog
    private let motion: Motion
    private let strings: SettingsStrings
    private lazy var moment = PreviewMoment(strings: strings, apps: apps)

    init(apps: AppCatalog, motion: Motion, strings: SettingsStrings) {
        self.apps = apps.installedOnly()
        self.motion = motion
        self.strings = strings
    }

    func screen() -> SettingsPreview {
        let timeline = PreviewTimeline(apps: apps, motion: motion)
        timeline.heightAnchor.constraint(equalToConstant: 184).isActive = true
        return SettingsPreview(timeline)
    }

    func gesture() -> SettingsPreview {
        SettingsPreview(ScrollGesturePreview(apps: apps, motion: motion))
    }

    func appsAndWindows() -> SettingsPreview {
        let details = moment.details
        let header = MomentHeaderView(apps: apps)
        header.show(details.header, siteIcon: nil)
        return .card(header, on: .day, description: LocalizedText.facts([details.header.title, details.header.subtitle, details.header.time].compactMap { $0 }))
    }

    func audio() -> SettingsPreview {
        let quotes = moment.details.quotes
        let lines = quotes.map { MomentInfoViewController.makeQuote($0) }
        let spoken = quotes.map { LocalizedText.facts([$0.source, $0.text]) }
        return .card(column(lines, spacing: 10), on: .twilight, description: LocalizedText.facts(spoken))
    }

    func keyboardAndClicks() -> SettingsPreview {
        let details = moment.details
        let actions = details.actions.filter { $0.kind == InputEventRecorder.typedTextKind || $0.kind == InputEventRecorder.clickKind }
        let mark = MomentInfoViewController.makeMomentMark(time: details.momentTime)
        let rows = actions.filter { !$0.isAfter }.map(action) + [mark] + actions.filter(\.isAfter).map(action)
        return .card(column(rows), on: .day, description: LocalizedText.facts(actions.map(\.text)))
    }

    func clipboard() -> SettingsPreview {
        let details = moment.details
        let header = MomentHeaderView(apps: apps)
        header.show(details.header, siteIcon: nil)
        let copied = details.actions.filter { $0.kind == InputEventRecorder.clipboardKind }
        let lines = column([header, divider()] + copied.map(action), spacing: 10)
        return .card(lines, on: .sunset, description: LocalizedText.facts([details.header.title] + copied.map(\.text)))
    }

    func nowPlaying() -> SettingsPreview {
        let details = moment.details
        let artwork = PreviewLandscape(sky: .sunset, sunPosition: 0.66)
        artwork.wantsLayer = true
        artwork.layer?.cornerRadius = 8
        artwork.layer?.cornerCurve = .continuous
        artwork.layer?.masksToBounds = true
        NSLayoutConstraint.activate([
            artwork.heightAnchor.constraint(equalToConstant: 64), artwork.widthAnchor.constraint(equalTo: artwork.heightAnchor),
        ])
        let app = "com.apple.Music"
        let source = NSStackView(views: [icon(apps.icon(for: app), side: 18), label(apps.name(for: app), secondary: true)])
        source.spacing = 4
        let text = column(details.stateLines.map(MomentInfoViewController.makeState) + [source], spacing: 6)
        let row = NSStackView(views: [artwork, text])
        row.spacing = 12
        return .card(row, on: .twilight, description: LocalizedText.facts(details.stateLines.map(\.text)))
    }

    func otherDevices() -> SettingsPreview {
        let reported = moment.details.reported
        let heading = MomentDescription.Group.Kind.reported.title
        let symbol = NSImageView(image: NSImage(systemSymbolName: "iphone", accessibilityDescription: nil) ?? NSImage())
        symbol.symbolConfiguration = .init(pointSize: 17, weight: .medium)
        let title = NSStackView(views: [symbol, label(heading, bold: true)])
        title.spacing = 6
        let lines = column([title, divider()] + reported.map(MomentInfoViewController.makeDetail))
        return .card(lines, on: .day, description: LocalizedText.facts(reported.flatMap { [$0.label, $0.value] }))
    }

    /// An ordinary collapsed banner. This never creates a notice or asks for permission.
    func notification() -> SettingsPreview {
        let banner = AudioOffer.banner(for: "Safari")
        let image = icon(NSApp.applicationIconImage ?? NSImage(), side: 38)
        let text = column([label(banner.title, bold: true), label(banner.body)], spacing: 2)
        let row = NSStackView(views: [image, text])
        row.spacing = 10
        return .card(row, on: .sunset, description: LocalizedText.facts([banner.title, banner.body]), width: 366, padding: 12, margin: 16)
    }

    /// A person token and the two kinds of interaction it can find. No search is run.
    func people() -> SettingsPreview {
        let sample = moment
        let messages = "com.apple.MobileSMS"
        let handle = PersonHandleRecord(
            handle: PersonHandle(identifier: "mira@example.com", app: nil), name: sample.name,
            lastDate: sample.date, bundleID: messages, contacts: []
        )
        let person = Person(handles: [handle], card: ContactCard(identifier: "example", name: sample.name, picture: nil))
        let token = SearchToken.person(person)
        let name = token.title(formatter: sample.formatter, appName: apps.name(for:))
        let portrait = PersonAvatar.image(picture: nil, name: name, badge: apps.icon(for: messages), side: 16)
        let field = SearchPanelView.makeField()
        field.isEditable = false
        field.isSelectable = false
        field.placeholderString = nil
        let personLabel = SearchPanelView.accessibilityLabel(of: token.kind, title: name)
        if TextFieldTokens.isAvailable {
            TextFieldTokens.set([.init(key: token.key, title: name, image: portrait, accessibilityLabel: personLabel)], in: field)
        } else {
            field.stringValue = name
        }
        let lens = NSImageView(image: SearchPanelView.fieldRowSymbol("magnifyingglass", accessibilityDescription: nil))
        lens.contentTintColor = .secondaryLabelColor
        let query = NSStackView(views: [lens, field])
        query.spacing = 10
        let grid = NSStackView()
        grid.spacing = 12
        let size = SearchResultItem.size
        var spoken = [personLabel]
        for (app, type, role, offset) in [(messages, "INSendMessageIntent", "sender", 0.0), ("com.apple.FaceTime", "INStartVideoCallIntent", "contacts", -960.0)] {
            let result = InteractionValue(type: type, bundleID: app, direction: "received", entities: [.init(role: role, name: name)])
            let tile = SearchResultTile(frame: .zero)
            tile.showPerson(person, in: result, apps: apps)
            tile.nameLabel.stringValue = result.titleWithGroup
            tile.dateLabel.stringValue = sample.formatter.string(for: sample.date.addingTimeInterval(offset))
            let picture = result.isCall ? callPicture() : messagePicture()
            picture.translatesAutoresizingMaskIntoConstraints = false
            let thumbnail = tile.thumbnailView
            thumbnail.addSubview(picture)
            grid.addArrangedSubview(tile)
            NSLayoutConstraint.activate([
                picture.leadingAnchor.constraint(equalTo: thumbnail.leadingAnchor), picture.trailingAnchor.constraint(equalTo: thumbnail.trailingAnchor),
                picture.topAnchor.constraint(equalTo: thumbnail.topAnchor), picture.bottomAnchor.constraint(equalTo: thumbnail.bottomAnchor),
                tile.widthAnchor.constraint(equalToConstant: size.width), tile.heightAnchor.constraint(equalToConstant: size.height),
            ])
            spoken.append(result.titleWithGroup)
        }
        let padding: CGFloat = 12
        return .card(column([query, divider(), grid], spacing: 10), on: .twilight, description: LocalizedText.facts(spoken),
                     width: 2 * (size.width + padding) + grid.spacing, padding: padding, margin: 18)
    }

    /// The two invented pictures in the search grid. The reply is the same place as in
    /// the audio and typed text examples.
    private func messagePicture() -> NSView {
        let picture = PreviewLandscape(sky: .day, sunPosition: 0.82)
        func bubble(_ text: String, reply: Bool) -> NSView {
            let box = NSBox()
            box.boxType = .custom
            box.borderWidth = 0
            box.cornerRadius = 12
            box.fillColor = reply ? .systemBlue : .white
            box.contentViewMargins = .zero
            let line = label(text)
            line.textColor = reply ? .white : .black
            line.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            line.preferredMaxLayoutWidth = SearchThumbnail.pointSize.width - 48
            line.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(line)
            NSLayoutConstraint.activate([
                line.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                line.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
                line.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
                line.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
            ])
            box.translatesAutoresizingMaskIntoConstraints = false
            picture.addSubview(box)
            return box
        }
        let question = bubble(moment.question, reply: false)
        let reply = bubble(moment.place, reply: true)
        NSLayoutConstraint.activate([
            question.leadingAnchor.constraint(equalTo: picture.leadingAnchor, constant: 12),
            question.bottomAnchor.constraint(equalTo: picture.centerYAnchor, constant: -3),
            reply.trailingAnchor.constraint(equalTo: picture.trailingAnchor, constant: -12),
            reply.topAnchor.constraint(equalTo: picture.centerYAnchor, constant: 3),
        ])
        return picture
    }

    private func callPicture() -> NSView {
        let picture = PreviewLandscape(sky: .sunset, sunPosition: 0.22)
        let portrait = icon(PersonAvatar.image(picture: nil, name: moment.name, badge: nil, side: 56), side: 56)
        portrait.translatesAutoresizingMaskIntoConstraints = false
        picture.addSubview(portrait)
        NSLayoutConstraint.activate([
            portrait.centerXAnchor.constraint(equalTo: picture.centerXAnchor), portrait.centerYAnchor.constraint(equalTo: picture.centerYAnchor),
        ])
        return picture
    }

    private func action(_ action: MomentDescription.Action) -> NSView {
        MomentInfoViewController.makeActionRow(time: action.time, symbolName: action.symbolName, text: action.text, lines: [], isSelectable: false)
    }

    private func column(_ lines: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let column = NSStackView(views: lines)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = spacing
        for line in lines {
            line.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor).isActive = true
            if line is NSBox { line.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        }
        return column
    }

    private func divider() -> NSBox {
        let divider = NSBox()
        divider.boxType = .separator
        return divider
    }

    private func label(_ text: String, bold: Bool = false, secondary: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = secondary ? .preferredFont(forTextStyle: .subheadline) : .systemFont(ofSize: NSFont.systemFontSize, weight: bold ? .semibold : .regular)
        if secondary { label.textColor = .secondaryLabelColor }
        label.isSelectable = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func icon(_ image: NSImage, side: CGFloat) -> NSImageView {
        let icon = NSImageView(image: image)
        icon.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: side), icon.heightAnchor.constraint(equalToConstant: side)])
        return icon
    }
}
