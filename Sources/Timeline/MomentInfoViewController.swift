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
    /// The width of the times in the timeline: as wide as "12:59:59 PM".
    static let timeWidth: CGFloat = 70
    /// How wide the text of a row of What Was Done may be: the group's width less the time
    /// and symbol columns and the spaces after them.
    static let actionTextWidth = groupWidth - timeWidth - symbolWidth - 12
    static let detailsLabelWidth: CGFloat = 96
    static let body = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small) + 1)
    static let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
}

/// How the moment's info shows its changes. Tests give their own, to see what is asked for.
struct MomentInfoMotion {
    /// Runs changes that show or hide part of the info, then `completion` once they are shown.
    var changeLayout: (_ changes: () -> Void, _ completion: @escaping @MainActor () -> Void) -> Void

    /// AppKit's own animation of a change of layout, implicit animation of the views' frames.
    /// With Reduce Motion, changes at once.
    static func system(reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) -> MomentInfoMotion {
        MomentInfoMotion(
            changeLayout: { changes, completion in
                NSAnimationContext.runAnimationGroup { context in
                    if reducesMotion() { context.duration = 0 } else { context.allowsImplicitAnimation = true }
                    changes()
                } completionHandler: {
                    MainActor.assumeIsolated { completion() }
                }
            }
        )
    }
}

/// The contents of the moment's info popover (`MomentDescription`), in levels. First what
/// the moment is: the header, with a mark when a source was not recorded then, and one line
/// of what was happening. Then one row for each group that holds something, closed, with a
/// summary of what is in it; a group opens in place under its row, and the groups the user
/// opened stay open for the next moment. A text can be read in full on a page of its own,
/// which takes the info's place at once, as a level in System Settings does.
/// It follows the moment the timeline shows, as an inspector follows the selection.
final class MomentInfoViewController: NSViewController {
    private(set) var details: MomentDescription
    private let preferences: Preferences
    private var siteIcon: NSImage?
    private let siteView = NSImageView()
    private let infoScrollView = NSScrollView()

    private let stack = NSStackView()
    private var groupViews: [MomentDescription.Group.Kind: GroupView] = [:]
    /// The page of a text shown in full, in place of the info while it is open.
    private var textPage: TextPage?
    /// The info's height, kept while a text in full is shown in its place.
    private var infoHeight: CGFloat = 0
    /// How changes are shown.
    var motion = MomentInfoMotion.system()


    /// - Parameters:
    ///   - siteIcon: The icon of the site the window in front showed, when the library holds one.
    ///   - preferences: Where the groups the user opened are remembered.
    init(details: MomentDescription, siteIcon: NSImage? = nil, preferences: Preferences) {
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
        fillStack()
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

    /// The info of the moment, in the stack: the header, the headline and the groups, each
    /// open as the user left it.
    private func fillStack() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        groupViews = [:]
        stack.addArrangedSubview(makeHeader())
        if let headline = details.headline { stack.addArrangedSubview(makeHeadline(headline)) }
        let groups = details.groups
        guard !groups.isEmpty else { return }
        addSeparator()
        let open = preferences.openMomentInfoGroups
        let list = NSStackView(views: groups.map { group in
            let view = GroupView(group: group, content: group.canOpen ? makeContent(of: group.kind) : nil, width: Metrics.contentWidth, column: Metrics.symbolWidth, indent: Metrics.groupIndent)
            view.isOpen = group.canOpen && open.contains(group.kind.rawValue)
            view.contents?.setOpen(view.isOpen)
            view.onToggle = { [weak self] isOpen in self?.setGroup(group.kind, isOpen: isOpen) }
            groupViews[group.kind] = view
            return view
        })
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        stack.addArrangedSubview(list)
    }

    /// Shows another moment in place, as an inspector shows the next selection: the groups
    /// stay as the user left them, and the popover keeps its place and its height.
    /// A text shown in full is the same text of the new moment, or the info when the new
    /// moment has no such text.
    func show(_ details: MomentDescription, siteIcon: NSImage?) {
        self.details = details
        self.siteIcon = siteIcon
        guard isViewLoaded else { return }
        fillStack()
        if let page = textPage {
            if let fullText = Self.fullTexts(of: details).first(where: { $0.title == page.title }) {
                page.show(fullText.text)
            } else {
                showInfo()
            }
        }
    }

    /// Every text of a moment that can be read in full.
    private static func fullTexts(of details: MomentDescription) -> [MomentDescription.FullText] {
        details.quotes.compactMap(\.fullText) + details.actions.compactMap(\.fullText) + details.texts.compactMap(\.fullText)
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
    /// covered from its top as its height changes, as `motion` shows changes.
    private func reveal(_ part: RevealView, isOpen: Bool) {
        let change = part.begin(opening: isOpen)
        view.layoutSubtreeIfNeeded()
        motion.changeLayout({
            part.move(opening: isOpen)
            view.layoutSubtreeIfNeeded()
        }, { part.end(opening: isOpen, change: change) })
    }

    private func addSeparator() {
        let separator = NSBox()
        separator.boxType = .separator
        stack.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalToConstant: Metrics.contentWidth).isActive = true
    }

    // MARK: First level

    /// The app's icon beside the window's title, the site or document, and the time, with a
    /// mark when a source was not recorded then.
    private func makeHeader() -> NSView {
        let icon = NSImageView()
        if let bundleID = details.header.bundleID {
            icon.image = AppCatalog.shared.icon(for: bundleID)
        } else {
            icon.image = NSImage(systemSymbolName: "questionmark.app.dashed", accessibilityDescription: "Unknown app")?
                .withSymbolConfiguration(.init(pointSize: 28, weight: .light))
            icon.contentTintColor = .tertiaryLabelColor
        }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: Metrics.iconSide), icon.heightAnchor.constraint(equalToConstant: Metrics.iconSide),
        ])

        let textWidth = Metrics.contentWidth - Metrics.iconSide - 10
        let title = NSTextField(wrappingLabelWithString: details.header.title)
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byTruncatingTail
        title.preferredMaxLayoutWidth = textWidth
        title.isSelectable = true
        var lines: [NSView] = [title]
        if let subtitle = details.header.subtitle {
            let label = NSTextField(labelWithString: subtitle)
            label.font = Metrics.small
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.isSelectable = true
            if details.header.host != nil {
                showSiteIcon()
                siteView.contentTintColor = .secondaryLabelColor
                siteView.imageScaling = .scaleProportionallyUpOrDown
                siteView.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([siteView.widthAnchor.constraint(equalToConstant: 14), siteView.heightAnchor.constraint(equalToConstant: 14)])
                let row = NSStackView(views: [siteView, label])
                row.spacing = 4
                lines.append(row)
            } else {
                lines.append(label)
            }
        }
        // A star the user put near the moment, after the time, as Photos marks a favorite.
        let timeLabel = NSTextField(labelWithString: details.header.time)
        timeLabel.font = Metrics.small
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.setAccessibilityLabel(details.header.isStarred ? "\(details.header.time), starred" : details.header.time)
        var timeRow: [NSView] = [timeLabel]
        if details.header.isStarred { timeRow.append(Self.symbolImage("star.fill", font: Metrics.small, color: .systemYellow, width: nil)) }
        lines.append(BaselineLine(timeRow, spacing: 6))
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        let header = NSStackView(views: [icon, text])
        header.alignment = .top
        header.spacing = 10
        return header
    }

    /// The one line of what was happening, under the header.
    private func makeHeadline(_ headline: MomentDescription.Headline) -> NSView {
        let text = NSTextField(labelWithString: headline.text)
        text.font = Metrics.body
        text.lineBreakMode = .byTruncatingTail
        text.isSelectable = true
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        text.toolTip = headline.text
        var views: [NSView] = [text]
        if let note = headline.note {
            let label = NSTextField(labelWithString: note)
            label.font = Metrics.small
            label.textColor = .tertiaryLabelColor
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(label)
        }
        let line = BaselineLine(views, spacing: 6)
        let row = MomentRow(symbol: Self.symbolImage(headline.symbolName), content: line, baseline: text)
        row.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.contentWidth).isActive = true
        return row
    }

    /// The site's own icon, or a globe while the library holds none for it.
    private func showSiteIcon() {
        siteView.image = siteIcon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    }

    /// Shows the icon of the site once it is known.
    func setSiteIcon(_ icon: NSImage) {
        siteIcon = icon
        showSiteIcon()
    }

    // MARK: Groups

    /// Opens or closes a group, as a click on its row does, and remembers it for the next moment.
    func setGroup(_ kind: MomentDescription.Group.Kind, isOpen: Bool) {
        guard let view = groupViews[kind], view.canOpen, let contents = view.contents else { return }
        view.isOpen = isOpen
        reveal(contents, isOpen: isOpen)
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

    private func makeContent(of kind: MomentDescription.Group.Kind) -> NSView {
        let rows: [NSView] = switch kind {
        case .said: makeQuotes()
        case .done: makeTimeline()
        case .text: makeTexts()
        case .windows: makeOtherWindows()
        case .states: makeStates()
        case .notRecorded: makeNotRecorded()
        case .details: [makeDetails()]
        }
        let column = NSStackView(views: rows)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = kind == .said ? 10 : kind == .windows ? 6 : Metrics.rowSpacing
        // A run's actions keep their spacing inside what reveals them, so that closed it takes no space.
        for case let run as RunRow in rows { column.setCustomSpacing(0, after: run) }
        return column
    }

    /// What was said, each as a quote with who said it and when under it.
    private func makeQuotes() -> [NSView] {
        details.quotes.map { quote in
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
                quote.symbolName, "\(quote.source) · \(quote.time)", color: .secondaryLabelColor
            ))
            var lines: [NSView] = [text, source]
            if let fullText = quote.fullText { lines.append(makeShowAll(fullText)) }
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
    }

    /// What was done, as a short timeline with the moment marked where it falls.
    private func makeTimeline() -> [NSView] {
        var rows: [NSView] = []
        var marked = false
        // The moment is marked as Calendar's day view marks the current time: the time at
        // the leading edge, and a dot in the symbol column from which a line runs across the
        // list, with "This Moment" at its end. It is not a control, so it is drawn in the
        // quiet colours of text, never in the accent colour.
        func markMoment() {
            let label = NSTextField(labelWithString: "This Moment")
            label.font = Metrics.small
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            let content = NSView()
            label.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(label)
            // The symbol column holds the place where the dot is drawn, for the row's
            // alignment; the dot and the line are one drawing.
            let place = Self.symbolImage("circle.fill", font: Metrics.small, scale: .small, color: .clear)
            let row = MomentRow(
                time: Self.timeLabel(details.momentTime), symbol: place, content: content, baseline: label
            )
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
            rows.append(row)
            marked = true
        }
        for entry in details.entries {
            if entry.isAfter && !marked { markMoment() }
            switch entry {
            case .action(let action):
                rows.append(makeActionRow(action))
            case .run(let run):
                // The run's row, which opens to its actions under it, one level in. The
                // actions stand as the list's rows do, a row's spacing apart, below the run's row.
                let actions = NSStackView(views: run.actions.map { makeActionRow($0, isInRun: true) })
                actions.orientation = .vertical
                actions.alignment = .leading
                actions.spacing = Metrics.rowSpacing
                actions.edgeInsets = NSEdgeInsets(top: Metrics.rowSpacing, left: 0, bottom: 0, right: 0)
                let contents = RevealView(actions)
                let row = makeActionRow(time: run.time, symbolName: run.symbolName, text: run.text, lines: [], isSelectable: false)
                rows.append(RunRow(row, label: "\(run.text), \(run.extent)") { [weak self] isOpen in
                    self?.reveal(contents, isOpen: isOpen)
                })
                rows.append(contents)
            }
        }
        if !marked { markMoment() }
        return rows
    }

    private func makeActionRow(_ action: MomentDescription.Action, isInRun: Bool = false) -> NSView {
        let width = Metrics.actionTextWidth - (isInRun ? MomentRow.levelIndent : 0)
        var lines: [NSView] = []
        if let detail = action.detail, !detail.isEmpty { lines.append(Self.quietLabel(detail, width: width)) }
        if let fullText = action.fullText { lines.append(makeShowAll(fullText)) }
        return makeActionRow(time: action.time, symbolName: action.symbolName, text: action.text, lines: lines, isInRun: isInRun)
    }

    /// A row of What Was Done: the time, the symbol, the text and the lines under it. A row of
    /// an action of a run is secondary to the run's row, as a child row in an outline is: one
    /// level in, so that its symbol stands under the run's text, with its symbol at the small
    /// scale and its text in the secondary colour, on the same baselines as every row.
    private func makeActionRow(
        time: String, symbolName: String, text string: String, lines: [NSView], isSelectable: Bool = true, isInRun: Bool = false
    ) -> NSView {
        let text = NSTextField(wrappingLabelWithString: string)
        text.font = Metrics.body
        text.isSelectable = isSelectable
        text.preferredMaxLayoutWidth = Metrics.actionTextWidth - (isInRun ? MomentRow.levelIndent : 0)
        if isInRun { text.textColor = .secondaryLabelColor }
        let column = NSStackView(views: [text] + lines)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        let symbol = isInRun ? Self.symbolImage(symbolName, scale: .small, color: .tertiaryLabelColor) : Self.symbolImage(symbolName)
        return MomentRow(time: Self.timeLabel(time), symbol: symbol, content: column, baseline: text, level: isInRun ? 1 : 0)
    }

    /// The text there was: from the app, in the picture, selected.
    private func makeTexts() -> [NSView] {
        details.texts.map { item in
            let title = NSTextField(labelWithString: item.title)
            title.font = Metrics.body
            let value = NSTextField(labelWithString: item.value)
            value.font = Metrics.body
            value.textColor = .secondaryLabelColor
            value.lineBreakMode = .byTruncatingTail
            value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            var line: [NSView] = [title, value]
            if let fullText = item.fullText { line.append(makeShowAllButton(fullText)) }
            let first = BaselineLine(line, spacing: 6)
            first.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.groupWidth - Metrics.symbolWidth - 6).isActive = true
            var lines: [NSView] = [first]
            if let detail = item.detail { lines.append(Self.quietLabel(detail, width: Metrics.groupWidth - Metrics.symbolWidth - 6)) }
            let column = NSStackView(views: lines)
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            return MomentRow(symbol: Self.symbolImage(item.symbolName), content: column, baseline: title)
        }
    }

    /// The other windows on screen, each with its app's icon.
    private func makeOtherWindows() -> [NSView] {
        details.otherWindows.map { window in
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
            let title = NSTextField(labelWithString: window.title)
            title.font = Metrics.body
            title.textColor = .secondaryLabelColor
            title.lineBreakMode = .byTruncatingTail
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let row = NSStackView(views: [icon, name, title])
            row.spacing = 6
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.groupWidth).isActive = true
            return row
        }
    }

    /// The states of the Mac that change what the moment was.
    private func makeStates() -> [NSView] {
        details.marks.map { mark in
            let label = NSTextField(wrappingLabelWithString: mark.text)
            label.font = Metrics.body
            label.preferredMaxLayoutWidth = Metrics.groupWidth - Metrics.symbolWidth - 6
            return MomentRow(symbol: Self.symbolImage(mark.symbolName), content: label, baseline: label)
        }
    }

    /// The rest of the record, as labels and values as Get Info's sections are.
    private func makeDetails() -> NSView {
        let grid = NSGridView()
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        let valueWidth = Metrics.groupWidth - Metrics.detailsLabelWidth - 8
        for row in details.details {
            let label = NSTextField(labelWithString: row.label)
            label.font = Metrics.small
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            let value = NSTextField(wrappingLabelWithString: row.value)
            value.font = Metrics.small
            value.isSelectable = true
            value.preferredMaxLayoutWidth = valueWidth
            value.lineBreakMode = .byCharWrapping
            var lines: [NSView] = [value]
            if let detail = row.detail, !detail.isEmpty { lines.append(Self.quietLabel(detail, width: valueWidth)) }
            let column = NSStackView(views: lines)
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            grid.addRow(with: [label, column])
        }
        if grid.numberOfRows > 0 {
            grid.column(at: 0).width = Metrics.detailsLabelWidth
            grid.column(at: 0).xPlacement = .trailing
            grid.rowAlignment = .firstBaseline
        }
        return grid
    }

    // MARK: Pieces

    /// A link in the run of the text, as Settings shows "Show All".
    private func makeShowAllButton(_ fullText: MomentDescription.FullText) -> NSButton {
        let button = ShowTextButton(title: "", target: self, action: #selector(showText(_:)))
        button.fullText = fullText
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: "Show All", attributes: [.font: Metrics.small, .foregroundColor: NSColor.linkColor])
        return button
    }

    /// "Show All" on a line of its own, its text in line with the text above it.
    private func makeShowAll(_ fullText: MomentDescription.FullText) -> NSView {
        let button = makeShowAllButton(fullText)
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

    /// How far a borderless button's title stands in from the button's edge: the button
    /// centers its title in a width a little larger than the title's.
    /// What was not recorded then: each source, why, and since when.
    private func makeNotRecorded() -> [NSView] {
        details.missing.map { missing in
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
    }

    private static func linkInset(of button: NSButton) -> CGFloat {
        (button.intrinsicContentSize.width - button.attributedTitle.size().width) / 2
    }

    private static func timeLabel(_ string: String) -> NSTextField {
        let label = NSTextField(labelWithString: string)
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .tertiaryLabelColor
        label.alignment = .right
        return label
    }


    /// A symbol of a row, at the rows' text size, centred in its column. A symbol image's
    /// alignment rectangle runs from the text's baseline to its cap height, so the view stands
    /// on the text's baseline as the symbol would in a line of that text.
    private static func symbolImage(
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
        // The page is as tall as its text, up to the limit, and keeps that height while it is
        // shown; Back gives the info back its own.
        infoHeight = preferredContentSize.height
        // The popover follows the preferred size and sizes the view to it; a view sized here
        // first would keep the popover at its old size.
        preferredContentSize.height = min(page.fittingHeight, Metrics.maximumHeight)
        show(page: page)
        view.window?.makeFirstResponder(page.textView)
    }

    /// Goes back from a text in full to the info, as the user left it.
    @objc private func showInfo() {
        guard textPage != nil else { return }
        textPage = nil
        preferredContentSize.height = infoHeight
        show(page: infoScrollView)
    }

    /// The view of the text shown in full, and the way back from it, for tests.
    var fullTextView: NSTextView? { textPage?.textView }
    var fullTextBackButton: NSButton? { textPage?.backButton }
    func showInfoPage() { showInfo() }

    /// Opens a text in full, for tests and previews.
    func showFullText(_ fullText: MomentDescription.FullText) {
        let button = ShowTextButton()
        button.fullText = fullText
        showText(button)
    }
}

/// A text in full: a back button and the text's title over the text, which scrolls.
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
    /// The title of the text, by which the same text of another moment is found.
    let title: String

    init(_ fullText: MomentDescription.FullText, target: AnyObject, back: Selector) {
        // The system's own text view in a scroll view, made to grow with its text and to
        // wrap at the scroll view's width.
        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        title = fullText.title
        super.init(frame: .zero)
        // The way back is drawn as a window's toolbar draws its back item on macOS 27: the
        // backward chevron at 20 points, regular, in a glass circle of the toolbar item's
        // 36 points. The chevron is centred by its optical centre, not by its image, whose
        // glyph stands to the left. ⌘[ is its shortcut.
        let symbol = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: "Back")!
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 20, weight: .regular, scale: .medium))!
        let backButton = NSButton(image: symbol.opticallyCentred(), target: target, action: back)
        backButton.bezelStyle = .glass
        backButton.borderShape = .circle
        backButton.imagePosition = .imageOnly
        backButton.keyEquivalent = "["
        backButton.keyEquivalentModifierMask = .command
        backButton.toolTip = "Back"
        self.backButton = backButton
        let title = NSTextField(labelWithString: fullText.title)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        for subview in [backButton, title, separator, scroll] {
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
            title.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: Self.titleSpacing),
            title.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.padding),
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
    func show(_ text: String) {
        guard text != textView.string else { return }
        textView.string = text
        textView.scrollToBeginningOfDocument(nil)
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
    private static let spacing: CGFloat = 6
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
/// highlight for a row under the pointer, as rows of a sidebar have; no mark of its own says
/// that it opens. With the keyboard it is in the key view loop and opens with Space; to
/// VoiceOver it is a disclosure triangle, open or closed, named with its text and count.
private final class RunRow: NSView {
    private let onToggle: (Bool) -> Void
    private let highlight = CALayer()
    private var trackingArea: NSTrackingArea?
    /// How far the highlight reaches beyond the row's content.
    private static let highlightOutset = NSSize(width: 6, height: 3)

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            setAccessibilityExpanded(isOpen)
            setAccessibilityValue(isOpen ? 1 : 0)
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
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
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

    override func mouseDown(with event: NSEvent) {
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

/// A group of the moment's info: a row with a disclosure triangle, the group's title and a
/// summary of what is in it at the trailing edge, as Finder's Get Info heads its sections; and
/// under it, when open, the group's contents. A click anywhere on the row opens or closes it.
/// A group whose summary says all there is has no triangle and does not open.
/// The row asks to open or close (`onToggle`); whoever shows the info sets `isOpen`.
private final class GroupView: NSStackView {
    var onToggle: ((Bool) -> Void)?
    let canOpen: Bool
    private let disclosure = NSButton()
    /// The group's contents, indented under the row; `nil` when the group does not open.
    private(set) var contents: RevealView?

    /// Whether the triangle shows the group open; its contents follow through `contents`.
    var isOpen: Bool {
        get { disclosure.state == .on }
        set { disclosure.state = newValue ? .on : .off }
    }

    init(group: MomentDescription.Group, content: NSView?, width: CGFloat, column: CGFloat, indent: CGFloat) {
        canOpen = content != nil
        super.init(frame: .zero)
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.bezelStyle = .disclosure
        disclosure.title = ""
        disclosure.target = self
        disclosure.action = #selector(disclosureClicked)
        disclosure.setAccessibilityLabel(group.kind.title)
        disclosure.isHidden = !canOpen
        let title = NSTextField(labelWithString: group.kind.title)
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let summary = NSTextField(labelWithString: group.summary)
        summary.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        summary.textColor = .tertiaryLabelColor
        summary.alignment = .right
        summary.lineBreakMode = .byTruncatingTail
        summary.toolTip = group.summary
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        summary.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let holder = NSView()
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(disclosure)
        holder.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: indent),
            disclosure.centerXAnchor.constraint(equalTo: holder.leadingAnchor, constant: column / 2),
        ])
        let row = NSStackView(views: [holder, title, summary])
        row.spacing = 0
        row.setCustomSpacing(12, after: title)
        row.alignment = .firstBaseline
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        // The holder has no text; it takes the title's height and the triangle its centre.
        NSLayoutConstraint.activate([
            holder.topAnchor.constraint(equalTo: title.topAnchor), holder.bottomAnchor.constraint(equalTo: title.bottomAnchor),
            disclosure.centerYAnchor.constraint(equalTo: title.centerYAnchor),
        ])
        if canOpen { row.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(rowClicked))) }
        orientation = .vertical
        alignment = .leading
        spacing = 0
        addArrangedSubview(row)
        if let content {
            // The space above and below the contents is part of what opens, so that closed the
            // group takes the row's height alone.
            let indented = NSStackView(views: [content])
            indented.edgeInsets = NSEdgeInsets(top: 8, left: indent, bottom: 6, right: 0)
            let contents = RevealView(indented)
            addArrangedSubview(contents)
            self.contents = contents
        }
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
