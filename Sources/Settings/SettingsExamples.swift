import AppKit

/// Illustrations built when a pane opens. Their only inputs are fixed examples, the
/// installed apps' artwork, the interface language and the display's motion preference.
final class SettingsExamples {
    private let apps: AppCatalog
    private let motion: Motion
    private let strings: SettingsStrings
    private lazy var moment = PreviewMoment(strings: strings, apps: apps)
    private lazy var recording = PreviewDesktop(moment: moment, apps: apps, strings: strings)

    init(apps: AppCatalog, motion: Motion, strings: SettingsStrings) {
        self.apps = apps.installedOnly()
        self.motion = motion
        self.strings = strings
    }

    func screen() -> SettingsPreview {
        let timeline = PreviewTimeline(apps: apps, motion: motion, recording: recording)
        timeline.heightAnchor.constraint(equalToConstant: PreviewDesktop.size.height).isActive = true
        let timelineTitle = strings(.init("Timeline", comment: "What VoiceOver calls the timeline at the bottom of the screen, whose value is the moment shown."))
        let names = PreviewDesktop.Window.allCases.map { apps.name(for: $0.rawValue) }
        return SettingsPreview(timeline, description: LocalizedText.facts([timelineTitle, names.formatted(.list(type: .and))]))
    }

    /// The timeline at one moment, at the size of the recorded display: filling the
    /// screen, or in the room of Cinema Mode.
    func timeline(in room: PreviewTimeline.Room) -> NSView {
        let timeline = PreviewTimeline(apps: apps, motion: motion, recording: recording, room: room, isStill: true)
        timeline.frame = NSRect(origin: .zero, size: PreviewDesktop.size)
        return timeline
    }

    static let gestureInstruction = LocalizedStringResource("Hold Control and Option while scrolling over any app.", comment: "Under Open with Scroll in Settings, Shortcuts. Control and Option are the two modifier keys to hold together.")

    func gesture() -> SettingsPreview {
        let gesture = ScrollGesturePreview(apps: apps, motion: motion, strings: strings, recording: recording)
        return SettingsPreview(gesture, description: strings(Self.gestureInstruction))
    }

    func windowText() -> SettingsPreview {
        let texts = moment.details.texts
        let lines = texts.map { MomentInfoViewController.makeText($0, in: nil) }
        return .card(column(lines), on: .day, description: LocalizedText.facts(texts.flatMap { [$0.title, $0.value] }), margin: 32)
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
        let copied = moment.details.actions.filter { $0.kind == InputEventRecorder.clipboardKind }
        return .card(column(copied.map(action)), on: .sunset, description: LocalizedText.facts(copied.map(\.text)))
    }

    func nowPlaying() -> SettingsPreview {
        let plays = moment.details.plays
        let width: CGFloat = 360, padding: CGFloat = 12
        let rows = plays.map { PlayView($0, width: width - 2 * padding, apps: apps, artwork: PreviewMoment.artwork(named:)) }
        let spoken = plays.flatMap { [$0.title, $0.subtitle, $0.applicationName].compactMap { $0 } }
        return .card(column(rows), on: .moonlight, description: LocalizedText.facts(spoken), width: width, padding: padding, margin: 40)
    }

    func otherDevices() -> SettingsPreview {
        let reported = moment.details.reported
        let rows = [MomentInfoViewController.makeNote(MomentDescription.reportedSource)]
            + reported.flatMap { [MomentInfoViewController.makeDevice($0.device)] + $0.items.map(MomentInfoViewController.makeReported) }
        let spoken = reported.flatMap { [$0.device] + $0.items.flatMap { [$0.text, $0.time] } }
        return .card(column(rows), on: .day, description: LocalizedText.facts(spoken))
    }

    /// An ordinary collapsed banner. This never creates a notice or asks for permission.
    func notification() -> SettingsPreview {
        let banner = AudioOffer.banner(for: apps.name(for: PreviewDesktop.Window.safari.rawValue))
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
        let size = SearchResultTile.size
        var spoken = [personLabel]
        let message = InteractionRecord(
            row: .event(1), deviceID: 2, date: sample.date, endDate: nil,
            value: InteractionValue(type: "INSendMessageIntent", bundleID: messages, direction: "received", entities: [
                .init(role: "senderHandle", identifier: handle.handle.identifier, name: name, handleType: "email"),
            ])
        )
        let faceTime = "com.apple.FaceTime"
        let call = InteractionRecord(
            row: .span(2), deviceID: 1, date: sample.date.addingTimeInterval(-960), endDate: sample.date.addingTimeInterval(-780),
            value: InteractionValue(type: "INStartVideoCallIntent", bundleID: faceTime, direction: "received", entities: [
                .init(role: "contactHandles", identifier: handle.handle.identifier, name: name, handleType: "email"),
            ])
        )
        let frame = FrameReference(id: 1, date: call.date, chunkRelativePath: "", chunkIndex: 0,
                                   bundleID: faceTime, appName: apps.name(for: faceTime), windowTitle: name, url: nil)
        for result in [SearchResult(interaction: message, frame: nil), SearchResult(interaction: call, frame: frame)] {
            let tile = SearchResultTile(apps: apps)
            tile.configure(with: result, person: person, formatter: sample.formatter) { _ in
                Self.callPicture(name: name)
            }
            grid.addArrangedSubview(tile)
            NSLayoutConstraint.activate([
                tile.widthAnchor.constraint(equalToConstant: size.width), tile.heightAnchor.constraint(equalToConstant: size.height),
            ])
            spoken.append(tile.nameLabel.stringValue)
            if let note = tile.unrecordedNote { spoken.append(note) }
        }
        let padding: CGFloat = 12
        return .card(column([query, divider(), grid], spacing: 10), on: .twilight, description: LocalizedText.facts(spoken),
                     width: 2 * (size.width + padding) + grid.spacing, padding: padding, margin: 18)
    }

    /// A recorded screen keeps its own appearance when the surrounding panel changes.
    /// Only the contents of the frame are drawn here. The grid makes its thumbnail.
    private static func callPicture(name: String) -> CGImage? {
        let size = SearchThumbnail.pointSize
        return PreviewLandscape.image(sky: .sunset, size: size, scale: 3, dark: false) {
            let window = NSRect(x: size.width * 0.23, y: 14, width: size.width * 0.63, height: size.height - 28)
            let shape = NSBezierPath(continuousRect: window, radius: 10)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setShadow(offset: CGSize(width: 0, height: -3), blur: 9, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            NSColor.black.setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            let dusk = NSColor(srgbRed: 0.3, green: 0.26, blue: 0.45, alpha: 1)
            NSGradient(starting: .black, ending: dusk)?.draw(in: shape, angle: 80)
            NSColor.white.withAlphaComponent(0.35).setStroke()
            shape.lineWidth = 0.5
            shape.stroke()
            for (index, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: window.minX + 8 + CGFloat(index) * 7, y: window.maxY - 11, width: 4, height: 4)).fill()
            }
            let avatar = PersonAvatar.image(picture: nil, name: name, badge: nil, side: 48)
            avatar.draw(in: NSRect(x: window.midX - 24, y: window.midY - 16, width: 48, height: 48))
            for (index, symbol) in ["video.fill", "mic.fill", "phone.down.fill"].enumerated() {
                let center = NSPoint(x: window.midX + CGFloat(index - 1) * 21, y: window.minY + 17)
                (index == 2 ? NSColor.systemRed : .white.withAlphaComponent(0.24)).setFill()
                NSBezierPath(ovalIn: NSRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)).fill()
                let image = LayeredSymbol.system(symbol).adding(.init(pointSize: 7, weight: .semibold)).adding(.init(hierarchicalColor: .white))
                image.draw(at: NSPoint(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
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

    private func label(_ text: String, bold: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: bold ? .semibold : .regular)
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
