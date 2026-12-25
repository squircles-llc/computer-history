import AppKit

/// The measures of the moment's info, shared by its rows.
private enum Metrics {
    static let width: CGFloat = 380
    static let maximumHeight: CGFloat = 560
    static let padding: CGFloat = 16
    /// The space between a header and what is under it.
    static let sectionSpacing: CGFloat = 12
    static let contentWidth = width - 2 * padding
    static let iconSide: CGFloat = 40
    static let rowSpacing: CGFloat = 8
    /// The column of the rows' symbols and the groups' disclosure triangles, one column for both.
    static let symbolWidth: CGFloat = 18
    /// How far a group's title and contents stand in: the symbol column and the space after it,
    /// so that they start where the text of the line above the groups starts.
    static let groupIndent: CGFloat = symbolWidth + 6
    static let groupWidth = contentWidth - groupIndent
    /// The width of the times in the timeline: as wide as "12:59:59 PM". A time on another day
    /// than the moment's says its day on a line above.
    static let timeWidth: CGFloat = 70
    /// How wide the text of a row of What Was Done may be: the group's width less the time
    /// and symbol columns and the spaces after them.
    static let actionTextWidth = groupWidth - timeWidth - symbolWidth - 12
    static let detailsLabelWidth: CGFloat = 96
    static let body = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small) + 1)
    static let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
}

/// The contents of the moment's info popover (`MomentDescription`), in levels. First what
/// the moment is: the header, one line of what was happening and what was playing. Then one row for each group
/// that holds something, closed, with its title only; a group opens in place under its row, and the groups the user
/// opened stay open for the next moment. A text can be read in full on a page of its own,
/// which takes the info's place at once, as a level in System Settings does.
/// It follows the moment the timeline shows, as an inspector follows the selection: each part
/// that says something else of the new moment is changed, and no other. A row that both
/// moments have keeps its view, with what the user did to it (a run left open, a text
/// selected), and the info stays scrolled to where it was.
final class MomentInfoViewController: NSViewController {
    private(set) var details: MomentDescription
    private let preferences: Preferences
    private(set) var siteIcon: Data?
    private let artwork: (String) async -> Artwork?
    private let pictures = PlayPictureView.makeCache()
    private let infoScrollView = NSScrollView()

    private let stack = NSStackView()
    private let header = MomentHeaderView()
    /// The line of what was happening, with what it says.
    private var headline: (shown: MomentDescription.Headline, view: NSView)?
    /// What played on this Mac at the moment, under the line of what was happening.
    private let playList = RowList<MomentDescription.Play>(spacing: 8)
    private let separator = NSBox()
    private let groupList = NSStackView()
    private var groupViews: [MomentDescription.Group.Kind: GroupView] = [:]
    /// The page of a text shown in full, in place of the info while it is open.
    private var textPage: TextPage?
    /// The info's height, kept while a text in full is shown in its place.
    private var infoHeight: CGFloat = 0
    /// The Show All that opened the text shown in full, and the group it stands in (`nil` for
    /// the first line), to which Back gives the keyboard focus: the button while it is still in
    /// the info, else the place it stood.
    private weak var showAllButton: NSButton?
    private var showAllGroup: MomentDescription.Group.Kind?
    /// How changes are shown.
    private let motion: Motion


    /// - Parameters:
    ///   - siteIcon: The icon of the site the window in front showed, when the library holds one.
    ///   - preferences: Where the groups the user opened are remembered.
    ///   - motion: How a part that opens or closes moves; AppKit's own duration is asked for.
    ///   - artwork: Reads the picture a play names when its thumbnail is missing.
    init(
        details: MomentDescription, siteIcon: Data? = nil, preferences: Preferences, motion: Motion,
        artwork: @escaping (String) async -> Artwork?
    ) {
        self.artwork = artwork
        self.motion = motion
        self.details = details
        self.siteIcon = siteIcon
        self.preferences = preferences
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        // Sized by its host from `preferredContentSize`, as a popover sizes its content.
        let root = NSView()
        let content = FlippedView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: Metrics.padding, left: Metrics.padding, bottom: Metrics.padding, right: Metrics.padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator
        groupList.orientation = .vertical
        groupList.alignment = .leading
        groupList.spacing = 6
        for part in [header, playList, separator, groupList] { stack.addArrangedSubview(part) }
        separator.widthAnchor.constraint(equalToConstant: Metrics.contentWidth).isActive = true
        showDetails()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: Metrics.width),
        ])
        content.translatesAutoresizingMaskIntoConstraints = false
        infoScrollView.documentView = content
        infoScrollView.drawsBackground = false
        infoScrollView.hasVerticalScroller = true
        infoScrollView.autohidesScrollers = true
        content.widthAnchor.constraint(equalTo: infoScrollView.contentView.widthAnchor).isActive = true

        view = root
        fitHeight()
        root.setFrameSize(preferredContentSize)
        show(page: infoScrollView)
    }

    /// Shows one page of the info, filling the popover, in place of the one shown.
    private func show(page: NSView) {
        view.subviews.forEach { $0.removeFromSuperview() }
        page.translatesAutoresizingMaskIntoConstraints = true
        page.autoresizingMask = [.width, .height]
        page.frame = view.bounds
        view.addSubview(page)
    }

    /// Shows `details` in the views. Each part is asked to show what it should, and changes
    /// only where that is something else than it shows: the header, the headline, each
    /// group's row, and in each group the rows that the moment before did not have. A group
    /// stays open or closed as it is; one that was not there opens as the user left it.
    private func showDetails() {
        header.show(details.header, siteIcon: siteIcon)
        if headline?.shown != details.headline {
            headline?.view.removeFromSuperview()
            headline = details.headline.map { ($0, makeHeadline($0)) }
            if let headline { stack.insertInOrder(headline.view, at: 1) }
        }
        // A play that the next moment has too keeps its view and its picture.
        playList.show(details.plays) { PlayView($0, width: Metrics.contentWidth, apps: .shared, pictures: pictures, artwork: artwork) }
        // Hidden, a stack view gives it no place and no spacing.
        playList.isHidden = details.plays.isEmpty
        let groups = details.groups
        // Hidden, a stack view gives them no place and no spacing.
        separator.isHidden = groups.isEmpty
        groupList.isHidden = groups.isEmpty
        for (kind, view) in groupViews where !groups.contains(where: { $0.kind == kind }) {
            view.removeFromSuperview()
            groupViews[kind] = nil
        }
        let open = preferences.openMomentInfoGroups
        // The groups come in one order always, so each new one has its place after those before it.
        for (index, group) in groups.enumerated() {
            let view = groupViews[group.kind] ?? {
                let view = GroupView(kind: group.kind, width: Metrics.contentWidth, column: Metrics.symbolWidth, indent: Metrics.groupIndent)
                view.isOpen = open.contains(group.kind.rawValue)
                view.contents.setOpen(view.isOpen)
                view.onToggle = { [weak self] isOpen in self?.setGroup(group.kind, isOpen: isOpen) }
                groupViews[group.kind] = view
                groupList.insertInOrder(view, at: index)
                return view
            }()
            view.show(rows: rows(of: group.kind), make: makeRow)
        }
    }

    /// Shows another moment in place, as an inspector shows the next selection: the groups
    /// stay as the user left them, and the popover keeps its place and its height. What the
    /// new moment has as the one before stays as it is, and the info stays scrolled to where
    /// it was: a list around the moment moves under the user as the moment moves on, as the
    /// timeline does.
    /// A text shown in full is the same text of the new moment (the same record, or the text of
    /// the window in front or of the picture), or the info when the new moment has no such text.
    func show(_ details: MomentDescription, siteIcon: Data?) {
        guard details != self.details || siteIcon != self.siteIcon else { return }
        self.details = details
        self.siteIcon = siteIcon
        guard isViewLoaded else { return }
        showDetails()
        if let page = textPage {
            if let fullText = Self.fullTexts(of: details).first(where: { $0.source == page.source }) {
                page.show(fullText)
            } else {
                showInfo()
            }
        }
    }

    /// The look of these apps (lower-case bundle identifiers) changed: the header and the
    /// other windows draw it again. Their names are in `details`, which a new description
    /// brings.
    func appsDidChange(_ changed: Set<String>) {
        guard isViewLoaded else { return }
        if let bundleID = details.header.bundleID, changed.contains(bundleID.lowercased()) { header.redraw() }
        if details.otherWindows.contains(where: { changed.contains($0.bundleID.lowercased()) }) {
            groupViews[.windows]?.show(rows: rows(of: .windows), make: makeRow, again: true)
        }
    }

    /// Every text of a moment that can be read in full.
    private static func fullTexts(of details: MomentDescription) -> [MomentDescription.FullText] {
        [details.headline?.whole].compactMap { $0 } + details.quotes.map(\.whole) + details.actions.map(\.whole)
            + details.texts.map(\.whole) + details.otherWindows.map(\.whole)
    }

    /// The popover opens as tall as the info, up to a limit beyond which the info scrolls, and
    /// keeps that height while it is shown. It hangs from its arrow, so a change of height
    /// would move its top, and with it the header and the row that was clicked; opening or
    /// closing part of the info moves only what is below that row, inside the popover, as rows
    /// of an outline in a fixed frame do.
    private func fitHeight() {
        preferredContentSize = NSSize(width: Metrics.width, height: min(stack.fittingSize.height, Metrics.maximumHeight))
    }

    /// Opens or closes part of the info: what is below it moves, and the part is revealed or
    /// covered from its top as its height changes, as `motion` shows changes. The popover keeps
    /// its height, so a part opened at the bottom of what is in view would open out of sight:
    /// the info scrolls in the same motion just far enough to show `showing`.
    private func reveal(_ part: RevealView, isOpen: Bool, showing: NSView? = nil) {
        let change = part.begin(opening: isOpen)
        view.layoutSubtreeIfNeeded()
        motion.animate(nil, {
            part.move(opening: isOpen)
            view.layoutSubtreeIfNeeded()
            if let showing { scrollToShow(showing) }
        }, { [weak self] in
            part.end(opening: isOpen, change: change)
            guard let self else { return }
            infoScrollView.reflectScrolledClipView(infoScrollView.contentView)
        })
    }

    /// Scrolls the info as little as shows all of `target` with the space of a row under it,
    /// as `scrollToVisible` does; nothing when that is in view.
    private func scrollToShow(_ target: NSView) {
        infoScrollView.documentView?.layoutSubtreeIfNeeded()
        var rect = target.bounds
        rect.size.height += Metrics.rowSpacing
        if !target.isFlipped { rect.origin.y -= Metrics.rowSpacing }
        target.scrollToVisible(rect)
    }

    // MARK: First level

    /// The one line of what was happening, under the header. Its group may not be shown when
    /// it holds nothing more, so the line itself gives the way to its whole text.
    private func makeHeadline(_ headline: MomentDescription.Headline) -> NSView {
        let text = Self.cutLabel(headline.text)
        text.isSelectable = true
        // How far from the moment it was comes first, whole and in the secondary colour: what
        // the line shows may have happened after the moment.
        var before: [NSView] = []
        if let note = headline.note {
            let label = NSTextField(labelWithString: note)
            label.font = Metrics.small
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            before.append(label)
        }
        let line = Self.makeCutLine(before: before, text: text, width: Metrics.contentWidth - Metrics.symbolWidth - MomentRow.spacing, whole: headline.whole, isInPart: headline.isInPart, in: self)
        let row = MomentRow(symbol: Self.symbolImage(headline.symbolName), content: line, baseline: text)
        row.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.contentWidth).isActive = true
        return row
    }

    /// Shows the icon of the site once it is known.
    func setSiteIcon(_ icon: Data) {
        siteIcon = icon
        header.show(details.header, siteIcon: icon)
    }

    // MARK: Groups

    /// Opens or closes a group, as a click on its row does, and remembers it for the next moment.
    func setGroup(_ kind: MomentDescription.Group.Kind, isOpen: Bool) {
        guard let view = groupViews[kind] else { return }
        view.isOpen = isOpen
        reveal(view.contents, isOpen: isOpen, showing: isOpen ? view.firstRow : nil)
        var open = preferences.openMomentInfoGroups
        if isOpen { open.insert(kind.rawValue) } else { open.remove(kind.rawValue) }
        preferences.openMomentInfoGroups = open
    }

    /// The rows of the lists under a view, for tests.
    static func rows(in view: NSView) -> [MomentRow] {
        (view as? MomentRow).map { [$0] } ?? view.subviews.flatMap { rows(in: $0) }
    }

    /// Opens or closes every run of actions, as a click on each does, for tests and previews.
    func setRunsOpen(_ isOpen: Bool) {
        runRows(in: view).forEach { $0.isOpen = isOpen }
    }

    /// Shows the hover highlight on every run of actions, for previews.
    func setRunsHighlighted(_ isHighlighted: Bool) {
        runRows(in: view).forEach { $0.isHighlighted = isHighlighted }
    }

    private func runRows(in view: NSView) -> [RunRow] {
        (view as? RunRow).map { [$0] } ?? view.subviews.flatMap { runRows(in: $0) }
    }

    /// Whether a group is open.
    func isGroupOpen(_ kind: MomentDescription.Group.Kind) -> Bool { groupViews[kind]?.isOpen == true }

    /// A row of a group: one thing the group lists, as it is shown. Two rows are equal when
    /// they look the same, so a row that the next moment has too keeps its view.
    fileprivate enum Row: Equatable {
        case quote(MomentDescription.Quote)
        case action(MomentDescription.Action)
        case run(MomentDescription.Run)
        /// The mark of the moment in What Was Done, with the moment's time.
        case moment(time: String)
        case text(MomentDescription.Text)
        case window(MomentDescription.Window)
        case stateLine(MomentDescription.StateLine)
        case missing(MomentDescription.Missing)
        case detail(MomentDescription.Detail)
        /// A quiet line that says something of every row under it.
        case note(String)
        /// A device, over what it reported.
        case device(String)
        /// One thing a device reported.
        case reported(MomentDescription.DeviceReport.Item)
    }

    private func rows(of kind: MomentDescription.Group.Kind) -> [Row] {
        switch kind {
        // Whether the sound of the moment was transcribed, when it was not, after what was.
        case .said: return details.quotes.map(Row.quote) + (details.speechNote.map { [Row.note($0)] } ?? [])
        case .done:
            // What was done, as a short timeline with the moment marked where it falls.
            var rows: [Row] = []
            var marked = false
            for entry in details.entries {
                if entry.isAfter, !marked {
                    rows.append(.moment(time: details.momentTime))
                    marked = true
                }
                switch entry {
                case .action(let action): rows.append(.action(action))
                case .run(let run): rows.append(.run(run))
                }
            }
            if !marked { rows.append(.moment(time: details.momentTime)) }
            return rows
        case .text: return details.texts.map(Row.text)
        case .windows: return details.otherWindows.map(Row.window)
        case .states: return details.stateLines.map(Row.stateLine)
        case .notRecorded: return details.missing.map(Row.missing)
        case .reported:
            // That macOS reported it is said once, over the devices, each with what it reported.
            return [.note(MomentDescription.reportedSource)] + details.reported.flatMap { [Row.device($0.device)] + $0.items.map(Row.reported) }
        case .details: return details.details.map(Row.detail)
        }
    }

    private func makeRow(_ row: Row) -> NSView {
        switch row {
        case .quote(let quote): Self.makeQuote(quote, showAll: quote.isInPart ? makeShowAll(quote.whole) : nil)
        case .action(let action): makeActionRow(action)
        case .run(let run): makeRun(run)
        case .moment(let time): Self.makeMomentMark(time: time)
        case .text(let text): Self.makeText(text, in: self)
        case .window(let window): makeOtherWindow(window)
        case .stateLine(let line): makeState(line)
        case .missing(let missing): makeNotRecorded(missing)
        case .detail(let detail): Self.makeDetail(detail)
        case .note(let text): Self.makeNote(text)
        case .device(let name): Self.makeDevice(name)
        case .reported(let item): Self.makeReported(item)
        }
    }

    /// Something said, as a quote with who said it and when under it.
    static func makeQuote(_ quote: MomentDescription.Quote, showAll: NSView? = nil) -> NSView {
        let bar = NSBox()
        bar.boxType = .custom
        bar.borderWidth = 0
        bar.fillColor = .quaternaryLabelColor
        bar.cornerRadius = 1
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: 3).isActive = true
        let text = NSTextField(wrappingLabelWithString: quote.text)
        text.font = Metrics.body
        text.isSelectable = true
        text.preferredMaxLayoutWidth = Metrics.groupWidth - 13
        let source = NSTextField(labelWithAttributedString: Self.symbolText(
            quote.symbolName, LocalizedText.facts([quote.source, quote.time]), color: .secondaryLabelColor
        ))
        var lines: [NSView] = [text, source]
        if let showAll { lines.append(showAll) }
        let column = NSStackView(views: lines)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 3
        let row = NSStackView(views: [bar, column])
        row.alignment = .top
        row.spacing = 10
        bar.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
        return row
    }

    /// The moment in What Was Done, marked as Calendar's day view marks the current time: the
    /// time at the leading edge, and a dot in the symbol column from which a line runs across
    /// the list, with "This Moment" at its end. It is not a control, so it is drawn in the
    /// quiet colours of text, never in the accent colour.
    static func makeMomentMark(time: String) -> NSView {
        let label = NSTextField(labelWithString: String(localized: "This Moment", comment: "In a moment's What Was Done, at the end of a line between the actions before and after the moment."))
        label.font = Metrics.small
        label.textColor = .secondaryLabelColor
        label.alignment = .trailing
        let content = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        // The symbol column holds the place where the dot is drawn, for the row's
        // alignment; the dot and the line are one drawing.
        let place = Self.symbolImage("circle.fill", font: Metrics.small, scale: .small, color: .clear)
        let row = MomentRow(time: Self.timeLabel(time), symbol: place, content: content, baseline: label)
        let line = MomentLine()
        line.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(line)
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            label.topAnchor.constraint(equalTo: content.topAnchor),
            label.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            // Across the list, to where the rows' text may reach.
            content.widthAnchor.constraint(equalToConstant: Metrics.actionTextWidth),
            line.leadingAnchor.constraint(equalTo: place.centerXAnchor, constant: -MomentLine.dotDiameter / 2),
            line.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -6),
            line.centerYAnchor.constraint(equalTo: place.centerYAnchor),
            line.heightAnchor.constraint(equalToConstant: MomentLine.dotDiameter),
        ])
        return row
    }

    /// A run's row, which opens to its actions under it, one level in. The actions stand as
    /// the list's rows do, a row's spacing apart, below the run's row; they keep their
    /// spacing inside what reveals them, so that closed the run takes its row's height alone.
    /// Their rows are made when the run is first opened: most runs never are, and a run can
    /// hold more rows than the rest of the info.
    private func makeRun(_ run: MomentDescription.Run) -> NSView {
        // The run's text leaves room for the chevron at the row's trailing end.
        let row = Self.makeActionRow(time: run.time, symbolName: run.symbolName, text: run.text, lines: [], isSelectable: false, reserving: RunRow.chevronRoom)
        let whole = NSStackView()
        whole.orientation = .vertical
        whole.alignment = .leading
        whole.spacing = 0
        var contents: RevealView?
        whole.addArrangedSubview(RunRow(row, label: String(localized: "momentInfo.run.label", defaultValue: "\(run.text), \(run.extent)", comment: "What VoiceOver says of a row of actions of one kind: what they were, then how many, as in “Pressed ⌘W 9 times, 9 actions”.")) { [weak self, weak whole] isOpen in
            guard let self, let whole else { return }
            let part = contents ?? {
                let actions = NSStackView(views: run.actions.map { self.makeActionRow($0, isInRun: true) })
                actions.orientation = .vertical
                actions.alignment = .leading
                actions.spacing = Metrics.rowSpacing
                actions.edgeInsets = NSEdgeInsets(top: Metrics.rowSpacing, left: 0, bottom: 0, right: 0)
                let part = RevealView(actions)
                whole.addArrangedSubview(part)
                contents = part
                return part
            }()
            reveal(part, isOpen: isOpen)
        })
        return whole
    }

    private func makeActionRow(_ action: MomentDescription.Action, isInRun: Bool = false) -> NSView {
        let width = Metrics.actionTextWidth - (isInRun ? MomentRow.levelIndent : 0)
        var lines: [NSView] = []
        if let detail = action.detail, !detail.isEmpty { lines.append(Self.quietLabel(detail, width: width)) }
        if action.isInPart { lines.append(makeShowAll(action.whole)) }
        return Self.makeActionRow(time: action.time, symbolName: action.symbolName, text: action.text, lines: lines, isInRun: isInRun)
    }

    /// A row of What Was Done: the time, the symbol, the text and the lines under it. A row of
    /// an action of a run is secondary to the run's row, as a child row in an outline is: one
    /// level in, so that its symbol stands under the run's text, with its symbol at the small
    /// scale and its text in the secondary colour, on the same baselines as every row.
    static func makeActionRow(
        time: String, symbolName: String, text string: String, lines: [NSView], isSelectable: Bool = true, isInRun: Bool = false, reserving: CGFloat = 0
    ) -> NSView {
        let text = NSTextField(wrappingLabelWithString: string)
        text.font = Metrics.body
        text.isSelectable = isSelectable
        text.preferredMaxLayoutWidth = Metrics.actionTextWidth - (isInRun ? MomentRow.levelIndent : 0) - reserving
        if isInRun { text.textColor = .secondaryLabelColor }
        let column = NSStackView(views: [text] + lines)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        let symbol = isInRun ? Self.symbolImage(symbolName, scale: .small, color: .tertiaryLabelColor) : Self.symbolImage(symbolName)
        return MomentRow(time: Self.timeLabel(time), symbol: symbol, content: column, baseline: text, level: isInRun ? 1 : 0)
    }

    /// A text there was: from the app, in the picture, selected.
    /// The example in Settings has no controller to open a second page.
    static func makeText(_ item: MomentDescription.Text, in controller: MomentInfoViewController?) -> NSView {
        let title = NSTextField(labelWithString: item.title)
        title.font = Metrics.body
        let value = Self.cutLabel(item.value)
        value.textColor = .secondaryLabelColor
        let first = makeCutLine(before: [title], text: value, width: Metrics.groupWidth - Metrics.symbolWidth - 6, whole: item.whole, isInPart: item.isInPart, in: controller)
        var lines: [NSView] = [first]
        if let detail = item.detail { lines.append(Self.quietLabel(detail, width: Metrics.groupWidth - Metrics.symbolWidth - 6)) }
        let column = NSStackView(views: lines)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return MomentRow(symbol: Self.symbolImage(item.symbolName), content: column, baseline: title)
    }

    /// Another window on screen, with its app's icon.
    private func makeOtherWindow(_ window: MomentDescription.Window) -> NSView {
        let icon = NSImageView(image: AppCatalog.shared.icon(for: window.bundleID))
        // At 16 points, centred in the symbol column, as the other lists' symbols are.
        icon.imageScaling = .scaleProportionallyDown
        icon.imageAlignment = .alignCenter
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: Metrics.symbolWidth), icon.heightAnchor.constraint(equalToConstant: 16),
        ])
        let name = NSTextField(labelWithString: window.applicationName)
        name.font = Metrics.body
        // A long title goes on in a second line before it is cut.
        let title = Self.cutLabel(window.title, lines: 2)
        title.textColor = .secondaryLabelColor
        let line = Self.makeCutLine(before: [name], text: title, width: Metrics.groupWidth - Metrics.symbolWidth - 6, whole: window.whole, isInPart: false, in: self)
        let row = NSStackView(views: [icon, line])
        row.alignment = .top
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.groupWidth).isActive = true
        return row
    }

    /// A state of the Mac that changes what the moment was, with since when under it.
    private func makeState(_ line: MomentDescription.StateLine) -> NSView {
        let width = Metrics.groupWidth - Metrics.symbolWidth - 6
        let label = NSTextField(wrappingLabelWithString: line.text)
        label.font = Metrics.body
        label.preferredMaxLayoutWidth = width
        let column = NSStackView(views: [label] + (line.detail.map { [Self.quietLabel($0, width: width)] } ?? []))
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return MomentRow(symbol: Self.symbolImage(line.symbolName), content: column, baseline: label)
    }

    /// A row of the rest of the record: a label and a value, as the rows of Get Info's
    /// sections are, the labels of all rows in one column that ends where the values begin.
    static func makeDetail(_ detail: MomentDescription.Detail) -> NSView {
        let valueWidth = Metrics.groupWidth - Metrics.detailsLabelWidth - 8
        let label = NSTextField(labelWithString: detail.label)
        label.font = Metrics.small
        label.textColor = .secondaryLabelColor
        label.alignment = .trailing
        let value = NSTextField(wrappingLabelWithString: detail.value)
        value.font = Metrics.small
        value.isSelectable = true
        value.preferredMaxLayoutWidth = valueWidth
        // An address or a path has no spaces to break at; words break between words.
        value.lineBreakMode = detail.isIdentifier ? .byCharWrapping : .byWordWrapping
        var lines: [NSView] = [value]
        if let note = detail.detail, !note.isEmpty {
            // An identifier under a value, such as an app's, can be copied as the value can.
            let label = Self.quietLabel(note, width: valueWidth)
            label.isSelectable = true
            lines.append(label)
        }
        let column = NSStackView(views: lines)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        let row = NSView()
        for view in [label, column] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            label.widthAnchor.constraint(equalToConstant: Metrics.detailsLabelWidth),
            label.firstBaselineAnchor.constraint(equalTo: value.firstBaselineAnchor),
            column.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            column.topAnchor.constraint(equalTo: row.topAnchor),
            column.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            column.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])
        return row
    }

    /// A line over the rows of a group that says something of all of them.
    static func makeNote(_ text: String) -> NSView {
        quietLabel(text, width: Metrics.groupWidth)
    }

    /// A device in Your Devices, as a heading over what it reported.
    static func makeDevice(_ name: String) -> NSView {
        let label = NSTextField(labelWithString: name)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = name
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.groupWidth).isActive = true
        return label
    }

    /// One thing a device reported, with when under it.
    static func makeReported(_ item: MomentDescription.DeviceReport.Item) -> NSView {
        let value = NSTextField(wrappingLabelWithString: item.text)
        value.font = Metrics.small
        value.isSelectable = true
        value.preferredMaxLayoutWidth = Metrics.groupWidth
        let column = NSStackView(views: [value, Self.quietLabel(item.time, width: Metrics.groupWidth)])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return column
    }

    // MARK: Pieces

    /// A text the info shows in at most `lines` lines, cut at its end where they are too short
    /// for it; its help tag holds all of it.
    private static func cutLabel(_ string: String, lines: Int = 1) -> NSTextField {
        let label = lines == 1 ? NSTextField(labelWithString: string) : NSTextField(wrappingLabelWithString: string)
        label.font = Metrics.body
        label.maximumNumberOfLines = lines
        // One line is cut at its end; more lines wrap between words and cut the last.
        label.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.toolTip = string
        return label
    }

    /// A line of the info whose text may be cut (`cutLabel`), after what stands before it. Every
    /// such line follows one rule: when it shows its text only in part, because the text is an
    /// excerpt (`isInPart`) or because it does not fit its lines in `width`, Show All after it
    /// opens `whole`. What stands before it, such as an app's name, takes at most half of the
    /// line and is cut at its end beyond that, with all of it in its help tag, so that the text
    /// and Show All always have room; what must never be cut (its compression resistance is
    /// required), such as how far from the moment the first line was, keeps its width.
    private static func makeCutLine(
        before: [NSView], text: NSTextField, width: CGFloat, whole: MomentDescription.FullText, isInPart: Bool, in controller: MomentInfoViewController?
    ) -> NSView {
        let spacing: CGFloat = 6
        var views = before + [text]
        let share = (width / 2 - spacing * CGFloat(before.count)) / CGFloat(max(before.count, 1))
        var room = width
        for view in before {
            let fitting = view.fittingSize.width
            guard view.contentCompressionResistancePriority(for: .horizontal) < .required else {
                room -= fitting + spacing
                continue
            }
            if fitting > share {
                if let label = view as? NSTextField {
                    label.lineBreakMode = .byTruncatingTail
                    label.toolTip = label.stringValue
                }
                view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                view.widthAnchor.constraint(lessThanOrEqualToConstant: share).isActive = true
            }
            room -= min(fitting, share) + spacing
        }
        if isInPart || Self.isCut(text, room: room) {
            let button = makeShowAllButton(whole, in: controller)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(button)
            room -= button.fittingSize.width + spacing
        }
        if text.maximumNumberOfLines != 1 { text.preferredMaxLayoutWidth = room }
        let line = BaselineLine(views, spacing: spacing)
        line.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        return line
    }

    /// Whether a label's text needs more than its lines at `room` points wide.
    static func isCut(_ label: NSTextField, room: CGFloat) -> Bool {
        guard label.maximumNumberOfLines != 1 else { return label.intrinsicContentSize.width > room }
        // Measured as AppKit lays the label out: the height the text needs at its width,
        // against that of its lines, each as high as one line of the same font.
        func height(_ string: String) -> CGFloat {
            let probe = NSTextField(wrappingLabelWithString: string)
            probe.font = label.font
            return probe.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: room, height: .greatestFiniteMagnitude)).height
        }
        return height(label.stringValue) > height("X") * CGFloat(label.maximumNumberOfLines) + 0.5
    }

    /// An action drawn as text in the run of the text, as System Settings shows "Show All": in
    /// the accent colour, as a borderless button is. The link colour is for a link to a web page.
    private static func makeShowAllButton(_ fullText: MomentDescription.FullText, in controller: MomentInfoViewController?) -> NSButton {
        let button = ShowTextButton(title: "", target: controller, action: controller == nil ? nil : #selector(MomentInfoViewController.showText(_:)))
        button.refusesFirstResponder = controller == nil
        button.fullText = fullText
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: String(localized: "Show All", comment: "A link under a text that shows only its start: shows the whole text."), attributes: [.font: Metrics.small, .foregroundColor: NSColor.controlAccentColor])
        return button
    }

    /// "Show All" on a line of its own, its text in line with the text above it.
    private func makeShowAll(_ fullText: MomentDescription.FullText) -> NSView {
        let button = Self.makeShowAllButton(fullText, in: self)
        // The button's title is inset from its edge; the link lines up with the text beside it.
        let holder = NSView()
        button.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: -Self.linkInset(of: button)),
            button.topAnchor.constraint(equalTo: holder.topAnchor),
            button.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            holder.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Self.linkInset(of: button)),
        ])
        return holder
    }

    /// A source that was not recorded then: why, and since when.
    private func makeNotRecorded(_ missing: MomentDescription.Missing) -> NSView {
        let title = NSTextField(labelWithString: missing.source)
        title.font = Metrics.body
        let reason = NSTextField(wrappingLabelWithString: missing.reason)
        reason.font = Metrics.body
        reason.textColor = .secondaryLabelColor
        reason.preferredMaxLayoutWidth = Metrics.groupWidth - Metrics.symbolWidth - 6
        let column = NSStackView(views: [title, reason, Self.quietLabel(missing.since, width: Metrics.groupWidth - Metrics.symbolWidth - 6)])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return MomentRow(symbol: Self.symbolImage(missing.symbolName), content: column, baseline: title)
    }

    /// How far a borderless button's title stands in from the button's edge: the button
    /// centers its title in a width a little larger than the title's.
    private static func linkInset(of button: NSButton) -> CGFloat {
        (button.intrinsicContentSize.width - button.attributedTitle.size().width) / 2
    }

    /// A time of a list, in its column; a day before the time wraps to a line of its own.
    fileprivate static func timeLabel(_ string: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.isSelectable = false
        label.preferredMaxLayoutWidth = Metrics.timeWidth
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .tertiaryLabelColor
        label.alignment = .trailing
        return label
    }


    /// A symbol of a row, at the rows' text size, centred in its column. A symbol image's
    /// alignment rectangle runs from the text's baseline to its cap height, so the view stands
    /// on the text's baseline as the symbol would in a line of that text.
    fileprivate static func symbolImage(
        _ name: String, font: NSFont = Metrics.body, scale: NSImage.SymbolScale = .medium, color: NSColor = .secondaryLabelColor,
        width: CGFloat? = Metrics.symbolWidth
    ) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: nil)!
        let view = NSImageView(image: image.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular, scale: scale)
        )!)
        view.contentTintColor = color
        view.imageAlignment = .alignCenter
        view.imageScaling = .scaleNone
        view.translatesAutoresizingMaskIntoConstraints = false
        if let width { view.widthAnchor.constraint(equalToConstant: width).isActive = true }
        return view
    }

    /// A symbol and a text in one run, so that a run of them wraps as text does.
    private static func symbolText(_ symbolName: String?, _ text: String, color: NSColor) -> NSAttributedString {
        let attributes: [NSAttributedString.Key: Any] = [.font: Metrics.small, .foregroundColor: color]
        let string = NSMutableAttributedString(string: text, attributes: attributes)
        guard let symbolName, let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) else { return string }
        let attachment = NSTextAttachment()
        attachment.image = image.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: Metrics.small.pointSize, weight: .regular).applying(.init(hierarchicalColor: color))
        )
        let symbol = NSMutableAttributedString(attachment: attachment)
        symbol.append(NSAttributedString(string: " "))
        symbol.addAttributes(attributes, range: NSRange(location: 0, length: symbol.length))
        string.insert(symbol, at: 0)
        return string
    }

    private static func quietLabel(_ string: String, width: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.font = Metrics.small
        label.textColor = .tertiaryLabelColor
        label.isSelectable = false
        label.preferredMaxLayoutWidth = width
        return label
    }

    // MARK: Full text

    /// Shows a text in full on a page of its own, made for it, in place of the info.
    @objc private func showText(_ sender: ShowTextButton) {
        guard let fullText = sender.fullText, textPage == nil else { return }
        let page = TextPage(fullText, target: self, back: #selector(showInfo))
        textPage = page
        showAllButton = sender
        showAllGroup = groupViews.first { sender.isDescendant(of: $0.value) }?.key
        // The page is as tall as its text, up to the limit, and keeps that height while it is
        // shown; Back gives the info back its own.
        infoHeight = preferredContentSize.height
        // The popover follows the preferred size and sizes the view to it; a view sized here
        // first would keep the popover at its old size.
        preferredContentSize.height = min(page.fittingHeight, Metrics.maximumHeight)
        show(page: page)
        view.window?.makeFirstResponder(page.textView)
    }

    /// Where Back puts the keyboard focus, as the info is now (see `showInfo`).
    var backFocusTarget: NSView? {
        func showAll(in view: NSView) -> NSView? {
            view is ShowTextButton ? view : view.subviews.lazy.compactMap(showAll(in:)).first
        }
        let button = showAllButton.flatMap { $0.isDescendant(of: infoScrollView) ? $0 : nil }
        let place = showAllGroup.map { groupViews[$0]?.focusTarget } ?? headline.flatMap { showAll(in: $0.view) }
        return button ?? place ?? details.groups.first.flatMap { groupViews[$0.kind]?.focusTarget }
    }

    /// Goes back from a text in full to the info, as the user left it, with the keyboard focus
    /// on the Show All that opened the text. When the info changed under the page and the
    /// button is gone, the focus goes to the place it stood: its group's row, or for the first
    /// line that line's Show All, else the first group's row. The text view that had the focus
    /// has left the window, so the focus always goes somewhere in the info.
    @objc private func showInfo() {
        guard textPage != nil else { return }
        textPage = nil
        preferredContentSize.height = infoHeight
        show(page: infoScrollView)
        if let target = backFocusTarget { view.window?.makeFirstResponder(target) }
        showAllButton = nil
        showAllGroup = nil
    }

    /// The view of the text shown in full, and the way back from it, for tests.
    var fullTextView: NSTextView? { textPage?.textView }
    /// The title of the text shown in full, for tests.
    var fullTextTitle: String? { textPage?.title }
    var fullTextBackButton: NSButton? { textPage?.backButton }
    var fullTextFindButton: NSButton? { textPage?.findButton }
    var infoScrollViewForTests: NSScrollView { infoScrollView }
    func firstRowForTests(of kind: MomentDescription.Group.Kind) -> NSView? { groupViews[kind]?.firstRow }
    var fullTextSubtitle: String? { textPage?.subtitle }
    func showInfoPage() { showInfo() }

    /// Opens a text in full, for tests and previews.
    func showFullText(_ fullText: MomentDescription.FullText) {
        let button = ShowTextButton()
        button.fullText = fullText
        showText(button)
    }
}

/// What the moment is, at the top of its info: the app's icon beside the window's title, the
/// site or document, and the time. While a recording plays, the time is another at every
/// second and the rest stays; then only the time's label changes.
private final class MomentHeaderView: NSStackView {
    private var shown: MomentDescription.Header?
    private var shownSiteIcon: Data?
    private let siteView = NSImageView()
    private var timeLabel: NSTextField?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        alignment = .top
        spacing = 10
        siteView.contentTintColor = .secondaryLabelColor
        siteView.imageScaling = .scaleProportionallyUpOrDown
        siteView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([siteView.widthAnchor.constraint(equalToConstant: 14), siteView.heightAnchor.constraint(equalToConstant: 14)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// - Parameter siteIcon: The icon of the site the window showed, when one is held.
    func show(_ header: MomentDescription.Header, siteIcon: Data?) {
        if siteIcon != shownSiteIcon || shown == nil {
            shownSiteIcon = siteIcon
            // The site's own icon, or a globe while none is held for it.
            siteView.image = siteIcon.flatMap(NSImage.init(data:)) ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        }
        guard header != shown else { return }
        if let shown, let timeLabel, header.isSameButForTime(as: shown) {
            timeLabel.stringValue = header.time
            timeLabel.setAccessibilityLabel(header.spokenTime)
        } else {
            arrangedSubviews.forEach { $0.removeFromSuperview() }
            fill(header)
        }
        shown = header
    }

    /// Draws the shown header again, as for an app icon known late.
    func redraw() {
        guard let header = shown else { return }
        shown = nil
        show(header, siteIcon: shownSiteIcon)
    }

    private func fill(_ header: MomentDescription.Header) {
        let icon = NSImageView()
        if let bundleID = header.bundleID {
            icon.image = AppCatalog.shared.icon(for: bundleID)
        } else {
            icon.image = NSImage(systemSymbolName: "questionmark.app.dashed", accessibilityDescription: String(localized: "Unknown app", comment: "What VoiceOver says of the icon shown when no app in front was recorded."))?
                .withSymbolConfiguration(.init(pointSize: 28, weight: .light))
            icon.contentTintColor = .tertiaryLabelColor
        }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: Metrics.iconSide), icon.heightAnchor.constraint(equalToConstant: Metrics.iconSide),
        ])

        let textWidth = Metrics.contentWidth - Metrics.iconSide - 10
        let title = NSTextField(wrappingLabelWithString: header.title)
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byWordWrapping
        title.cell?.truncatesLastVisibleLine = true
        // All of a title cut in its two lines; Details does not repeat it.
        title.toolTip = header.title
        title.preferredMaxLayoutWidth = textWidth
        title.isSelectable = true
        var lines: [NSView] = [title]
        if let subtitle = header.subtitle {
            let label = NSTextField(labelWithString: subtitle)
            label.font = Metrics.small
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.isSelectable = true
            if header.host != nil {
                let row = NSStackView(views: [siteView, label])
                row.spacing = 4
                lines.append(row)
            } else {
                lines.append(label)
            }
        }
        // A marker the user put near the moment, after the time, as Photos shows a favorite.
        let timeLabel = NSTextField(labelWithString: header.time)
        timeLabel.font = Metrics.small
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.setAccessibilityLabel(header.spokenTime)
        self.timeLabel = timeLabel
        var timeRow: [NSView] = [timeLabel]
        if header.hasMarker {
            let marker = NSImageView(image: MarkerSymbol.marked(font: Metrics.small, others: .secondaryLabelColor))
            marker.imageScaling = .scaleNone
            timeRow.append(marker)
        }
        lines.append(BaselineLine(timeRow, spacing: 6))
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        addArrangedSubview(icon)
        addArrangedSubview(text)
    }
}

private extension MomentDescription.Header {
    /// The time as VoiceOver reads it, with the marker that stands after it.
    var spokenTime: String {
        hasMarker ? String(localized: "\(time), marker", comment: "What VoiceOver says of a moment's time when the user added a marker at it.") : time
    }

    /// Whether two headers say the same of everything but the time.
    func isSameButForTime(as other: Self) -> Bool {
        bundleID == other.bundleID && title == other.title && subtitle == other.subtitle && host == other.host && hasMarker == other.hasMarker
    }
}

private extension NSStackView {
    /// Arranges a view at an index, and puts it at the same place among the subviews: a stack
    /// view adds a view it arranges after its other subviews, wherever it arranges it, and
    /// the key view loop and VoiceOver go through the subviews in their order.
    func insertInOrder(_ view: NSView, at index: Int) {
        if index < arrangedSubviews.count {
            addSubview(view, positioned: .below, relativeTo: arrangedSubviews[index])
        } else {
            addSubview(view)
        }
        insertArrangedSubview(view, at: index)
    }
}

/// The rows of a group, one under the other. Shown other rows, it changes by their difference
/// from the rows it shows (`CollectionDifference`): a row that is in both keeps its view, a row
/// that is gone loses it, and a new row gets one, in its place.
private final class RowList<Row: Equatable>: NSStackView {
    private var rows: [Row] = []

    init(spacing: CGFloat) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ rows: [Row], make: (Row) -> NSView) {
        // The difference lists what to take out from the end backward, then what to put in
        // from the start forward, so each offset holds when its turn comes.
        for change in rows.difference(from: self.rows) {
            switch change {
            case .remove(let offset, _, _): arrangedSubviews[offset].removeFromSuperview()
            case .insert(let offset, let row, _): insertInOrder(make(row), at: offset)
            }
        }
        self.rows = rows
    }
}

/// A text in full: a back button, the text's title with who or what it is of and when, and a
/// Find button over the text, which scrolls.
private final class TextPage: NSView {
    /// A toolbar item's side on macOS 27, and the toolbar's inset around it: its items are
    /// 36-point controls in a bar 52 points high.
    private static let itemSide: CGFloat = 36
    private static let itemInset: CGFloat = 8
    private static let headerHeight = itemSide + 2 * itemInset
    /// The space between a toolbar's back item and the window's title beside it.
    private static let titleSpacing: CGFloat = 12

    let textView: NSTextView
    private(set) var backButton: NSButton!
    private(set) var findButton: NSButton!
    private let titleLabel = NSTextField(labelWithString: "")
    var title: String { titleLabel.stringValue }
    private let subtitleLabel = NSTextField(labelWithString: "")
    /// What the text is of, by which the same text of another moment is found.
    let source: MomentDescription.FullText.Source

    init(_ fullText: MomentDescription.FullText, target: AnyObject, back: Selector) {
        // The system's own text view in a scroll view, made to grow with its text and to
        // wrap at the scroll view's width.
        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        source = fullText.source
        super.init(frame: .zero)
        // The way back is drawn as a window's toolbar draws its back item on macOS 27: the
        // backward chevron at 20 points, regular, in a glass circle of the toolbar item's
        // 36 points. The chevron is centred by its optical centre, not by its image, whose
        // glyph stands to the left. ⌘[ is its shortcut.
        let symbol = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: String(localized: "Back", comment: "A button or command that goes back to the view shown before: the back button of a page or of the Settings window, or the View menu’s command for Settings."))!
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 20, weight: .regular, scale: .medium))!
        let backButton = NSButton(image: symbol.opticallyCentred(), target: target, action: back)
        backButton.bezelStyle = .glass
        backButton.borderShape = .circle
        backButton.imagePosition = .imageOnly
        backButton.keyEquivalent = "["
        backButton.keyEquivalentModifierMask = .command
        backButton.toolTip = String(localized: "Back", comment: "A button or command that goes back to the view shown before: the back button of a page or of the Settings window, or the View menu’s command for Settings.")
        self.backButton = backButton
        // Find as a window's toolbar has it: the magnifying glass in the same glass circle at
        // the trailing edge, with ⌘F; it shows the text view's own find bar.
        let findSymbol = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: Self.findTitle)!
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular, scale: .medium))!
        let findButton = NSButton(image: findSymbol.opticallyCentred(), target: textView, action: #selector(NSTextView.performTextFinderAction(_:)))
        findButton.tag = NSTextFinder.Action.showFindInterface.rawValue
        findButton.bezelStyle = .glass
        findButton.borderShape = .circle
        findButton.imagePosition = .imageOnly
        findButton.keyEquivalent = "f"
        findButton.keyEquivalentModifierMask = .command
        findButton.toolTip = Self.findTitle
        self.findButton = findButton
        let title = titleLabel
        title.stringValue = fullText.title
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.font = Metrics.small
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titles = NSStackView(views: [title, subtitleLabel])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        titles.detachesHiddenViews = true
        showSubtitle(fullText.subtitle)
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = Metrics.body
        textView.textColor = .labelColor
        // The text stands on the info's margins: the inset and the line's own padding make
        // them up.
        textView.textContainerInset = NSSize(width: Metrics.padding - textView.textContainer!.lineFragmentPadding, height: Metrics.padding)
        textView.string = fullText.text
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        let separator = NSBox()
        separator.boxType = .separator
        for subview in [backButton, titles, findButton, separator, scroll] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        // The header row is a toolbar's height, with the circle inset by a toolbar's inset
        // around its items, and the title the toolbar's space after the circle.
        NSLayoutConstraint.activate([
            backButton.widthAnchor.constraint(equalToConstant: Self.itemSide),
            backButton.heightAnchor.constraint(equalToConstant: Self.itemSide),
            backButton.topAnchor.constraint(equalTo: topAnchor, constant: Self.itemInset),
            backButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.itemInset),
            titles.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: Self.titleSpacing),
            titles.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: findButton.leadingAnchor, constant: -Self.titleSpacing),
            findButton.widthAnchor.constraint(equalToConstant: Self.itemSide),
            findButton.heightAnchor.constraint(equalToConstant: Self.itemSide),
            findButton.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            findButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.itemInset),
            separator.topAnchor.constraint(equalTo: topAnchor, constant: Self.headerHeight),
            // The separator is one line high, and the text takes the rest of the page. A
            // separator box's own height is not known at its first layout: left to it, the box
            // took the page's height and drew its line across the middle, with no room left
            // for the text.
            separator.heightAnchor.constraint(equalToConstant: 1),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// How tall the page is with all of its text, at the info's width.
    var fittingHeight: CGFloat {
        setFrameSize(NSSize(width: Metrics.width, height: Metrics.maximumHeight))
        layoutSubtreeIfNeeded()
        guard let layout = textView.textLayoutManager else { return Metrics.maximumHeight }
        layout.ensureLayout(for: layout.documentRange)
        return Self.headerHeight + 1 + layout.usageBoundsForTextContainer.height.rounded(.up) + 2 * textView.textContainerInset.height
    }

    /// Shows the same kind of text of another moment, from its start.
    func show(_ fullText: MomentDescription.FullText) {
        // The same record's text may be of another window or app at the next moment.
        titleLabel.stringValue = fullText.title
        showSubtitle(fullText.subtitle)
        guard fullText.text != textView.string else { return }
        textView.string = fullText.text
        textView.scrollToBeginningOfDocument(nil)
    }

    private func showSubtitle(_ subtitle: String?) {
        subtitleLabel.stringValue = subtitle ?? ""
        subtitleLabel.toolTip = subtitle
        subtitleLabel.isHidden = subtitle?.isEmpty ?? true
    }

    /// Who or what the text is of and when, as its page shows it, for tests.
    var subtitle: String? { subtitleLabel.isHidden ? nil : subtitleLabel.stringValue }

    private static var findTitle: String {
        String(localized: "textPage.find", defaultValue: "Find", comment: "The help tag and VoiceOver label of the button on the page of a text shown in full that finds words in it (⌘F).")
    }
}

/// A button that carries the text it shows.
private final class ShowTextButton: NSButton {
    var fullText: MomentDescription.FullText?
}

/// Views side by side on one first baseline, the first's: a line of texts of different sizes,
/// or of a text and a button, without the rounding a stack view's centring brings.
private final class BaselineLine: NSView {
    init(_ views: [NSView], spacing: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        var constraints: [NSLayoutConstraint] = []
        var previous: NSView?
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            constraints += [
                view.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
                view.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            ]
            let hug = view.topAnchor.constraint(equalTo: topAnchor)
            hug.priority = .defaultLow
            constraints.append(hug)
            if let previous {
                constraints.append(view.leadingAnchor.constraint(equalTo: previous.trailingAnchor, constant: spacing))
                constraints.append(view.firstBaselineAnchor.constraint(equalTo: views[0].firstBaselineAnchor))
            } else {
                constraints.append(view.leadingAnchor.constraint(equalTo: leadingAnchor))
            }
            previous = view
        }
        if let previous { constraints.append(previous.trailingAnchor.constraint(equalTo: trailingAnchor)) }
        NSLayoutConstraint.activate(constraints)
    }

    override var firstBaselineOffsetFromTop: CGFloat { subviews.first.map { $0.frame.minY + $0.firstBaselineOffsetFromTop } ?? 0 }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A row of a list in the moment's info: a time column when the list has times, a symbol
/// column, and the row's text, with the time and the symbol on the first baseline of the text.
/// Every list of the info is made of these rows, so their columns and baselines line up.
final class MomentRow: NSView {
    /// The space after the time and after the symbol.
    static let spacing: CGFloat = 6
    /// How far a row of the next level stands in: its symbol under the text of its parent.
    static let levelIndent: CGFloat = Metrics.symbolWidth + spacing

    /// - Parameter baseline: The text in `content` whose first baseline the row stands on.
    let symbol: NSImageView
    private let time: NSTextField?
    private let baselineView: NSView

    /// - Parameter level: 0 for a row of the list, 1 for a row under another.
    init(time: NSTextField? = nil, symbol: NSImageView, content: NSView, baseline: NSView, level: Int = 0) {
        self.symbol = symbol
        self.time = time
        self.level = level
        baselineView = baseline
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        var columns: [NSView] = [symbol, content]
        if let time { columns.insert(time, at: 0) }
        for view in columns {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        var constraints = [
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: Self.spacing),
            symbol.firstBaselineAnchor.constraint(equalTo: baseline.firstBaselineAnchor),
            symbol.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
        ]
        if let time {
            constraints += [
                time.leadingAnchor.constraint(equalTo: leadingAnchor),
                time.widthAnchor.constraint(equalToConstant: Metrics.timeWidth),
                time.firstBaselineAnchor.constraint(equalTo: baseline.firstBaselineAnchor),
                time.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
                // A time with its day is two lines, which may be taller than the text beside it.
                time.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
                symbol.leadingAnchor.constraint(equalTo: time.trailingAnchor, constant: Self.spacing + CGFloat(level) * Self.levelIndent),
            ]
        } else {
            constraints.append(symbol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CGFloat(level) * Self.levelIndent))
        }
        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The row's text, its symbol and its time, for tests: the views that share its baseline.
    var columns: [NSView] { [baselineView, symbol] + (time.map { [$0] } ?? []) }
    var hasTime: Bool { time != nil }
    let level: Int
}

/// A part of the info that opens and closes under the row that opens it, as a section of
/// Finder's Get Info window does: its contents stand at its top, and it shows as much of them
/// as its height, which goes from nothing to all of them, so that they are revealed and
/// covered from the top while what is below moves. Closed, its contents are hidden.
final class RevealView: NSView {
    private let content: NSView
    /// Holds the height while it changes, and while closed.
    private var height: NSLayoutConstraint!
    /// Counts the changes begun, so that the end of one that another followed does nothing.
    private var change = 0

    init(_ content: NSView) {
        self.content = content
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        height = heightAnchor.constraint(equalToConstant: 0)
        // Open and still, the contents give the height.
        let fits = bottomAnchor.constraint(equalTo: content.bottomAnchor)
        fits.priority = .defaultHigh
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor), content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor), fits, height,
        ])
        content.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var isOpen: Bool { !content.isHidden }

    /// Opens or closes at once.
    func setOpen(_ isOpen: Bool) {
        change += 1
        content.isHidden = !isOpen
        height.isActive = !isOpen
    }

    /// Before a change: the contents are shown, and the height held where it is. Returns what
    /// names the change, for its end.
    func begin(opening: Bool) -> Int {
        change += 1
        height.constant = content.isHidden ? 0 : frame.height
        height.isActive = true
        content.isHidden = false
        return change
    }

    /// The change itself, in an animation: the height goes to all of the contents, or to nothing.
    func move(opening: Bool) {
        height.constant = opening ? content.fittingSize.height : 0
    }

    /// After the change, unless another has begun since: open, the contents give the height
    /// again; closed, they are hidden.
    func end(opening: Bool, change: Int) {
        guard change == self.change else { return }
        if opening { height.isActive = false } else { content.isHidden = true }
    }
}

/// The mark of the moment in What Was Done: a dot and a line that runs on from it, drawn as
/// one shape in one colour, so that they meet without a gap or a darker overlap.
final class MomentLine: NSView {
    static let dotDiameter: CGFloat = 6

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(ovalIn: NSRect(x: 0, y: (bounds.height - Self.dotDiameter) / 2, width: Self.dotDiameter, height: Self.dotDiameter))
        path.append(NSBezierPath(rect: NSRect(x: Self.dotDiameter / 2, y: bounds.midY - 0.5, width: max(0, bounds.width - Self.dotDiameter / 2), height: 1)))
        path.windingRule = .nonZero
        NSColor.tertiaryLabelColor.setFill()
        path.fill()
    }
}

/// A run of actions folded into one row, which opens to them on a click, with the system's
/// highlight for a row under the pointer, as rows of a sidebar have, and the system's
/// disclosure chevron at its trailing end. With the keyboard it is in the key view loop and opens with Space; to
/// VoiceOver it is a disclosure triangle, open or closed, named with its text and count.
private final class RunRow: NSView {
    private let onToggle: (Bool) -> Void
    /// The system's disclosure chevron at the row's trailing end, pointing right while the run
    /// is closed and down while it is open. It only shows the state: the row takes the click,
    /// and VoiceOver reads the row itself as the disclosure triangle.
    private let chevron = NSButton()
    /// The room the chevron and the space before it take at the row's trailing end.
    static let chevronRoom: CGFloat = 22
    /// Names the chevron among the info's disclosure buttons.
    static let chevronIdentifier = NSUserInterfaceItemIdentifier("runChevron")
    private let highlight = CALayer()
    private var trackingArea: NSTrackingArea?
    /// How far the highlight reaches beyond the row's content.
    private static let highlightOutset = NSSize(width: 6, height: 3)

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            setAccessibilityExpanded(isOpen)
            setAccessibilityValue(isOpen ? 1 : 0)
            chevron.state = isOpen ? .on : .off
            onToggle(isOpen)
        }
    }

    var isHighlighted = false {
        didSet { needsDisplay = true }
    }

    init(_ content: NSView, label: String, onToggle: @escaping (Bool) -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false
        highlight.cornerRadius = 5
        layer?.addSublayer(highlight)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        chevron.setButtonType(.pushOnPushOff)
        chevron.bezelStyle = .disclosure
        chevron.title = ""
        chevron.refusesFirstResponder = true
        // Neither the button nor its cell is an element of its own: the row is the triangle.
        chevron.setAccessibilityElement(false)
        chevron.cell?.setAccessibilityElement(false)
        chevron.identifier = Self.chevronIdentifier
        chevron.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)
        // On the centre of the first line, where the row's symbol stands.
        let line = (content as? MomentRow)?.symbol ?? content
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor),
            chevron.centerYAnchor.constraint(equalTo: line.centerYAnchor),
            // As wide as the list, as a sidebar's row is, whatever the length of its text.
            widthAnchor.constraint(equalToConstant: Metrics.groupWidth),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityLabel(label)
        setAccessibilityExpanded(false)
        setAccessibilityValue(0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        highlight.frame = bounds.insetBy(dx: -Self.highlightOutset.width, dy: -Self.highlightOutset.height)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlight.backgroundColor = isHighlighted ? NSColor.quaternarySystemFill.cgColor : nil
        }
    }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    // The whole row takes the click; its text is not for selecting.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    // The row takes the press, and toggles when it is released over the row, as a button does:
    // dragging away before the release does nothing.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        isOpen.toggle()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHighlighted = true }
    override func mouseExited(with event: NSEvent) { isHighlighted = false }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { isOpen.toggle() } else { super.keyDown(with: event) }
    }

    override var focusRingMaskBounds: NSRect {
        bounds.insetBy(dx: -Self.highlightOutset.width, dy: -Self.highlightOutset.height)
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 5, yRadius: 5).fill()
    }

    override func accessibilityPerformPress() -> Bool {
        isOpen.toggle()
        return true
    }
}

/// A group of the moment's info: a row with a disclosure triangle and the group's title, as
/// Finder's Get Info heads its sections; and under it, when open, the group's contents. A
/// click anywhere on the row opens or closes it.
/// The row asks to open or close (`onToggle`); whoever shows the info sets `isOpen`.
private final class GroupView: NSStackView {
    var onToggle: ((Bool) -> Void)?
    private let disclosure = NSButton()
    /// The group's contents, indented under the row.
    let contents: RevealView
    /// The rows of the contents.
    private let list: RowList<MomentInfoViewController.Row>

    /// What takes the keyboard focus for the group: its disclosure triangle.
    var focusTarget: NSView { disclosure }
    /// The first row of the contents, which opening the group brings into view.
    var firstRow: NSView? { list.arrangedSubviews.first }

    /// Whether the triangle shows the group open; its contents follow through `contents`.
    var isOpen: Bool {
        get { disclosure.state == .on }
        set { disclosure.state = newValue ? .on : .off }
    }

    init(kind: MomentDescription.Group.Kind, width: CGFloat, column: CGFloat, indent: CGFloat) {
        list = RowList(spacing: kind == .said ? 10 : kind == .windows || kind == .reported || kind == .details ? 6 : Metrics.rowSpacing)
        // The space above and below the contents is part of what opens, so that closed the
        // group takes the row's height alone.
        let indented = NSStackView(views: [list])
        indented.edgeInsets = NSEdgeInsets(top: 8, left: indent, bottom: 6, right: 0)
        contents = RevealView(indented)
        super.init(frame: .zero)
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.bezelStyle = .disclosure
        disclosure.title = ""
        disclosure.target = self
        disclosure.action = #selector(disclosureClicked)
        disclosure.setAccessibilityLabel(kind.title)
        let title = NSTextField(labelWithString: kind.title)
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        title.textColor = .secondaryLabelColor
        // The triangle stands in the indent, outside the arranged views. The row is as wide
        // as the info, so that a click anywhere on it opens the group.
        let row = NSStackView(views: [title])
        row.edgeInsets = NSEdgeInsets(top: 0, left: indent, bottom: 0, right: 0)
        row.alignment = .firstBaseline
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(disclosure)
        NSLayoutConstraint.activate([
            disclosure.centerXAnchor.constraint(equalTo: row.leadingAnchor, constant: column / 2),
            disclosure.centerYAnchor.constraint(equalTo: title.centerYAnchor),
        ])
        row.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(rowClicked)))
        orientation = .vertical
        alignment = .leading
        spacing = 0
        addArrangedSubview(row)
        addArrangedSubview(contents)
    }

    /// Shows the group's rows; `again` makes each row anew, as for an app icon known late.
    func show(rows: [MomentInfoViewController.Row], make: (MomentInfoViewController.Row) -> NSView, again: Bool = false) {
        if again { list.show([], make: make) }
        list.show(rows, make: make)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func rowClicked() {
        disclosure.state = isOpen ? .off : .on
        disclosureClicked()
    }

    /// The triangle has turned already; the contents follow when `isOpen` is set.
    @objc private func disclosureClicked() {
        onToggle?(isOpen)
    }
}
