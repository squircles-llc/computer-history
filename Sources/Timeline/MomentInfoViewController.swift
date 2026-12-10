import AppKit

/// The contents of the moment's info popover (`MomentDescription`), in levels. First what
/// the moment is: the header, with a mark when a source was not recorded then, and one line
/// of what was happening. Then one row for each group that holds something, closed, with a
/// summary of what is in it; a group opens in place under its row, and the groups the user
/// opened stay open for the next moment. A text can be read in full on a page of its own.
final class MomentInfoViewController: NSViewController {
    private let details: MomentDescription
    private let preferences: Preferences
    private var siteIcon: NSImage?
    private let siteView = NSImageView()
    private let infoScrollView = NSScrollView()
    private let stack = NSStackView()
    private var heightConstraint: NSLayoutConstraint?
    private let missingList = NSStackView()
    private var groupViews: [MomentDescription.Group.Kind: GroupView] = [:]
    private let textPage = NSView()
    private let textTitle = NSTextField(labelWithString: "")
    private let textView = NSTextView()

    private enum Metrics {
        static let width: CGFloat = 380
        static let maximumHeight: CGFloat = 560
        static let padding: CGFloat = 16
        static let contentWidth = width - 2 * padding
        static let iconSide: CGFloat = 40
        static let rowSpacing: CGFloat = 8
        /// How far a group's contents stand in from its row: the width of its disclosure triangle.
        static let groupIndent: CGFloat = 18
        static let groupWidth = contentWidth - groupIndent
        /// The width of the times in the timeline: as wide as "12:59:59 PM".
        static let timeWidth: CGFloat = 70
        static let symbolWidth: CGFloat = 18
        static let detailsLabelWidth: CGFloat = 96
        static let body = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small) + 1)
        static let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
    }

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
        let root = NSView()
        let content = FlippedView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: Metrics.padding, left: Metrics.padding, bottom: Metrics.padding, right: Metrics.padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(makeHeader())
        if !details.missing.isEmpty {
            makeMissingList()
            stack.addArrangedSubview(missingList)
        }
        if let headline = details.headline { stack.addArrangedSubview(makeHeadline(headline)) }
        let groups = details.groups
        if !groups.isEmpty {
            addSeparator()
            let open = preferences.openMomentInfoGroups
            let list = NSStackView(views: groups.map { group in
                let view = GroupView(group: group, content: group.canOpen ? makeContent(of: group.kind) : nil, width: Metrics.contentWidth, indent: Metrics.groupIndent)
                view.isOpen = group.canOpen && open.contains(group.kind.rawValue)
                view.onToggle = { [weak self] isOpen in self?.groupToggled(group.kind, isOpen: isOpen) }
                groupViews[group.kind] = view
                return view
            })
            list.orientation = .vertical
            list.alignment = .leading
            list.spacing = 6
            stack.addArrangedSubview(list)
        }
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
        infoScrollView.translatesAutoresizingMaskIntoConstraints = false
        content.widthAnchor.constraint(equalTo: infoScrollView.contentView.widthAnchor).isActive = true

        root.addSubview(infoScrollView)
        makeTextPage()
        textPage.isHidden = true
        root.addSubview(textPage)
        let height = root.heightAnchor.constraint(equalToConstant: 0)
        heightConstraint = height
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Metrics.width),
            height,
            infoScrollView.topAnchor.constraint(equalTo: root.topAnchor),
            infoScrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            infoScrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            infoScrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            textPage.topAnchor.constraint(equalTo: root.topAnchor),
            textPage.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            textPage.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            textPage.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        view = root
        fitHeight()
    }

    /// The popover is as tall as the info, up to a limit beyond which the info scrolls.
    private func fitHeight() {
        let height = min(stack.fittingSize.height, Metrics.maximumHeight)
        heightConstraint?.constant = height
        preferredContentSize = NSSize(width: Metrics.width, height: height)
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
        let timeLabel = NSTextField(labelWithAttributedString: Self.symbolText(
            details.header.isStarred ? "star.fill" : nil, details.header.time, color: .secondaryLabelColor, symbolColor: .systemYellow,
            trailing: true
        ))
        timeLabel.setAccessibilityLabel(details.header.isStarred ? "\(details.header.time), starred" : details.header.time)
        var timeRow: [NSView] = [timeLabel]
        if !details.missing.isEmpty { timeRow.append(makeMissingMark()) }
        let time = NSStackView(views: timeRow)
        time.spacing = 8
        lines.append(time)
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        let header = NSStackView(views: [icon, text])
        header.alignment = .top
        header.spacing = 10
        return header
    }

    /// A quiet mark after the time when a source was not recorded then. Its help tag says
    /// which and why; a click shows the same under the header.
    private func makeMissingMark() -> NSView {
        let button = NSButton(title: "", target: self, action: #selector(toggleMissing))
        button.isBordered = false
        button.attributedTitle = Self.symbolText("eye.slash", "Not recorded", color: .tertiaryLabelColor)
        button.toolTip = details.missing.map(\.line).joined(separator: "\n")
        button.setAccessibilityLabel("Not recorded: " + details.missing.map(\.line).joined(separator: "; "))
        return button
    }

    private func makeMissingList() {
        for missing in details.missing {
            missingList.addArrangedSubview(Self.quietLabel(missing.line, width: Metrics.contentWidth - Metrics.iconSide - 10))
        }
        missingList.orientation = .vertical
        missingList.alignment = .leading
        missingList.spacing = 2
        missingList.edgeInsets = NSEdgeInsets(top: 0, left: Metrics.iconSide + 10, bottom: 0, right: 0)
        missingList.isHidden = true
    }

    @objc private func toggleMissing() {
        missingList.isHidden.toggle()
        fitHeight()
    }

    /// Shows or hides what was not recorded, for tests and previews.
    func showMissing(_ isShown: Bool) {
        missingList.isHidden = !isShown
        fitHeight()
    }

    /// The one line of what was happening, under the header.
    private func makeHeadline(_ headline: MomentDescription.Headline) -> NSView {
        let symbol = Self.symbolView(headline.symbolName)
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.widthAnchor.constraint(equalToConstant: Metrics.symbolWidth).isActive = true
        let text = NSTextField(labelWithString: headline.text)
        text.font = Metrics.body
        text.lineBreakMode = .byTruncatingTail
        text.isSelectable = true
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        text.toolTip = headline.text
        var views: [NSView] = [symbol, text]
        if let note = headline.note {
            let label = NSTextField(labelWithString: note)
            label.font = Metrics.small
            label.textColor = .tertiaryLabelColor
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(label)
        }
        let row = NSStackView(views: views)
        row.alignment = .firstBaseline
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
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

    private func groupToggled(_ kind: MomentDescription.Group.Kind, isOpen: Bool) {
        var open = preferences.openMomentInfoGroups
        if isOpen { open.insert(kind.rawValue) } else { open.remove(kind.rawValue) }
        preferences.openMomentInfoGroups = open
        fitHeight()
    }

    /// Opens or closes a group, as a click on its row does, for tests and previews.
    func setGroup(_ kind: MomentDescription.Group.Kind, isOpen: Bool) {
        guard let view = groupViews[kind], view.canOpen else { return }
        view.isOpen = isOpen
        groupToggled(kind, isOpen: isOpen)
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
        case .details: [makeDetails()]
        }
        let column = NSStackView(views: rows)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = kind == .said ? 10 : kind == .windows ? 6 : Metrics.rowSpacing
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
        func markMoment() {
            let time = Self.timeLabel(details.momentTime, color: .controlAccentColor)
            let dot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)!
                .withSymbolConfiguration(.init(pointSize: 6, weight: .regular))!)
            dot.contentTintColor = .controlAccentColor
            let label = NSTextField(labelWithString: "This Moment")
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            label.textColor = .controlAccentColor
            rows.append(Self.timelineRow(time: time, symbol: dot, content: label))
            marked = true
        }
        for action in details.actions {
            if action.isAfter && !marked { markMoment() }
            let text = NSTextField(wrappingLabelWithString: action.text)
            text.font = Metrics.body
            text.isSelectable = true
            text.preferredMaxLayoutWidth = Metrics.groupWidth - Metrics.timeWidth - Metrics.symbolWidth - 12
            var lines: [NSView] = [text]
            if let detail = action.detail, !detail.isEmpty { lines.append(Self.quietLabel(detail, width: text.preferredMaxLayoutWidth)) }
            if let fullText = action.fullText { lines.append(makeShowAll(fullText)) }
            let column = NSStackView(views: lines)
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            rows.append(Self.timelineRow(time: Self.timeLabel(action.time), symbol: Self.symbolView(action.symbolName), content: column))
        }
        if !marked { markMoment() }
        return rows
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
            if let fullText = item.fullText { line.append(makeShowAll(fullText)) }
            let first = NSStackView(views: line)
            first.spacing = 6
            first.translatesAutoresizingMaskIntoConstraints = false
            first.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.groupWidth - Metrics.symbolWidth - 6).isActive = true
            var lines: [NSView] = [first]
            if let detail = item.detail { lines.append(Self.quietLabel(detail, width: Metrics.groupWidth - Metrics.symbolWidth - 6)) }
            let column = NSStackView(views: lines)
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            return Self.symbolRow(item.symbolName, column)
        }
    }

    /// The other windows on screen, each with its app's icon.
    private func makeOtherWindows() -> [NSView] {
        details.otherWindows.map { window in
            let icon = NSImageView(image: AppCatalog.shared.icon(for: window.bundleID))
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16)])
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
            return Self.symbolRow(mark.symbolName, label)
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
    private func makeShowAll(_ fullText: MomentDescription.FullText) -> NSView {
        let button = ShowTextButton(title: "", target: self, action: #selector(showText(_:)))
        button.fullText = fullText
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: "Show All", attributes: [.font: Metrics.small, .foregroundColor: NSColor.linkColor])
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
    private static func linkInset(of button: NSButton) -> CGFloat {
        (button.intrinsicContentSize.width - button.attributedTitle.size().width) / 2
    }

    private static func timelineRow(time: NSView, symbol: NSView, content: NSView) -> NSView {
        time.translatesAutoresizingMaskIntoConstraints = false
        time.widthAnchor.constraint(equalToConstant: Metrics.timeWidth).isActive = true
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.widthAnchor.constraint(equalToConstant: Metrics.symbolWidth).isActive = true
        let row = NSStackView(views: [time, symbol, content])
        row.alignment = .firstBaseline
        row.spacing = 6
        return row
    }

    private static func symbolRow(_ symbolName: String, _ content: NSView) -> NSView {
        let symbol = symbolView(symbolName)
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.widthAnchor.constraint(equalToConstant: Metrics.symbolWidth).isActive = true
        let row = NSStackView(views: [symbol, content])
        row.alignment = .firstBaseline
        row.spacing = 6
        return row
    }

    private static func timeLabel(_ string: String, color: NSColor = .tertiaryLabelColor) -> NSTextField {
        let label = NSTextField(labelWithString: string)
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = color
        label.alignment = .right
        return label
    }

    private static func symbolView(_ name: String, color: NSColor = .secondaryLabelColor) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: nil)!
        let view = NSImageView(image: image.withSymbolConfiguration(.init(pointSize: NSFont.smallSystemFontSize + 1, weight: .regular))!)
        view.contentTintColor = color
        return view
    }

    /// A symbol and a text in one run, so that a run of them wraps as text does.
    private static func symbolText(
        _ symbolName: String?, _ text: String, color: NSColor, symbolColor: NSColor? = nil, trailing: Bool = false
    ) -> NSAttributedString {
        let attributes: [NSAttributedString.Key: Any] = [.font: Metrics.small, .foregroundColor: color]
        let string = NSMutableAttributedString(string: text, attributes: attributes)
        guard let symbolName, let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) else { return string }
        var configuration = NSImage.SymbolConfiguration(pointSize: NSFont.smallSystemFontSize, weight: .regular)
        configuration = configuration.applying(.init(hierarchicalColor: symbolColor ?? color))
        let attachment = NSTextAttachment()
        attachment.image = image.withSymbolConfiguration(configuration)
        let symbol = NSMutableAttributedString(attachment: attachment)
        symbol.addAttributes(attributes, range: NSRange(location: 0, length: symbol.length))
        if trailing {
            string.append(NSAttributedString(string: " ", attributes: attributes))
            string.append(symbol)
        } else {
            symbol.append(NSAttributedString(string: " ", attributes: attributes))
            string.insert(symbol, at: 0)
        }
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

    private func makeTextPage() {
        let back = NSButton(image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")!, target: self, action: #selector(showInfo))
        back.bezelStyle = .accessoryBarAction
        back.isBordered = false
        textTitle.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        textTitle.lineBreakMode = .byTruncatingTail
        let header = NSStackView(views: [back, textTitle])
        header.spacing = 4
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = Metrics.body
        textView.textContainerInset = NSSize(width: Metrics.padding - 5, height: 8)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let separator = NSBox()
        separator.boxType = .separator
        for subview in [header, separator, scroll] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            textPage.addSubview(subview)
        }
        textPage.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: textPage.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: textPage.leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(lessThanOrEqualTo: textPage.trailingAnchor, constant: -Metrics.padding),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: textPage.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: textPage.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: textPage.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: textPage.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: textPage.bottomAnchor),
        ])
    }

    @objc private func showText(_ sender: ShowTextButton) {
        guard let fullText = sender.fullText else { return }
        textTitle.stringValue = fullText.title
        textView.string = fullText.text
        textView.textColor = .labelColor
        textView.scrollToBeginningOfDocument(nil)
        infoScrollView.isHidden = true
        textPage.isHidden = false
    }

    @objc private func showInfo() {
        textPage.isHidden = true
        infoScrollView.isHidden = false
    }

    /// Opens a text in full, for tests and previews.
    func showFullText(_ fullText: MomentDescription.FullText) {
        let button = ShowTextButton()
        button.fullText = fullText
        showText(button)
    }
}

/// A button that carries the text it shows.
private final class ShowTextButton: NSButton {
    var fullText: MomentDescription.FullText?
}

/// A group of the moment's info: a row with a disclosure triangle, the group's title and a
/// summary of what is in it at the trailing edge, as Finder's Get Info heads its sections; and
/// under it, when open, the group's contents. A click anywhere on the row opens or closes it.
/// A group whose summary says all there is has no triangle and does not open.
private final class GroupView: NSStackView {
    var onToggle: ((Bool) -> Void)?
    let canOpen: Bool
    private let disclosure = NSButton()
    /// The group's contents, indented under the row; `nil` when the group does not open.
    private var contentHolder: NSView?

    var isOpen: Bool {
        get { disclosure.state == .on }
        set {
            disclosure.state = newValue ? .on : .off
            contentHolder?.isHidden = !newValue
        }
    }

    init(group: MomentDescription.Group, content: NSView?, width: CGFloat, indent: CGFloat) {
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
            disclosure.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            disclosure.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
        ])
        let row = NSStackView(views: [holder, title, summary])
        row.spacing = 0
        row.setCustomSpacing(12, after: title)
        row.alignment = .centerY
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        holder.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
        if canOpen { row.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(rowClicked))) }
        orientation = .vertical
        alignment = .leading
        spacing = 8
        addArrangedSubview(row)
        if let content {
            let indented = NSStackView(views: [content])
            indented.edgeInsets = NSEdgeInsets(top: 0, left: indent, bottom: 6, right: 0)
            indented.isHidden = true
            addArrangedSubview(indented)
            contentHolder = indented
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func rowClicked() {
        disclosure.state = isOpen ? .off : .on
        disclosureClicked()
    }

    @objc private func disclosureClicked() {
        contentHolder?.isHidden = !isOpen
        onToggle?(isOpen)
    }
}
