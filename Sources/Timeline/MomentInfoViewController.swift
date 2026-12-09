import AppKit

/// The contents of the moment's info popover (`MomentDescription`): a header that says what
/// the moment is, the states that stand out as small marks, what was said as quotes, what
/// was done as a short timeline around the moment, the text there was, the other windows,
/// what could not be recorded, and the rest behind Details. A text can be read in full on a
/// page of its own.
final class MomentInfoViewController: NSViewController {
    private let details: MomentDescription
    private var siteIcon: NSImage?
    private let siteView = NSImageView()
    private let infoScrollView = NSScrollView()
    private let stack = NSStackView()
    private let detailsGrid = NSGridView()
    private let detailsButton = NSButton()
    private var heightConstraint: NSLayoutConstraint?
    private let textPage = NSView()
    private let textTitle = NSTextField(labelWithString: "")
    private let textView = NSTextView()

    private enum Metrics {
        static let width: CGFloat = 380
        static let maximumHeight: CGFloat = 560
        static let padding: CGFloat = 16
        static let contentWidth = width - 2 * padding
        static let iconSide: CGFloat = 40
        static let groupSpacing: CGFloat = 14
        static let rowSpacing: CGFloat = 8
        /// The width of the times in the timeline: as wide as "12:59:59 PM".
        static let timeWidth: CGFloat = 70
        static let symbolWidth: CGFloat = 18
        static let detailsLabelWidth: CGFloat = 96
        static let body = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small) + 1)
        static let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
    }

    /// - Parameter siteIcon: The icon of the site the window in front showed, when the
    ///   library holds one.
    init(details: MomentDescription, siteIcon: NSImage? = nil) {
        self.details = details
        self.siteIcon = siteIcon
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView()
        let content = FlippedView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.groupSpacing
        stack.edgeInsets = NSEdgeInsets(top: Metrics.padding, left: Metrics.padding, bottom: Metrics.padding, right: Metrics.padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(makeHeader())
        if !details.marks.isEmpty { stack.addArrangedSubview(makeMarks()) }
        addSeparator()
        if !details.quotes.isEmpty || details.speechNote != nil { stack.addArrangedSubview(makeQuotes()) }
        stack.addArrangedSubview(makeTimeline())
        stack.addArrangedSubview(makeTexts())
        if !details.otherWindows.isEmpty { stack.addArrangedSubview(makeOtherWindows()) }
        if !details.missing.isEmpty { stack.addArrangedSubview(makeMissing()) }
        addSeparator()
        stack.addArrangedSubview(makeDetails())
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

    // MARK: Header

    /// The app's icon beside the window's title, the site or document, and the time.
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
        title.maximumNumberOfLines = 3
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
        lines.append(timeLabel)
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        let header = NSStackView(views: [icon, text])
        header.alignment = .top
        header.spacing = 10
        return header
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

    /// The states that stand out, as a run of small marks that wraps.
    private func makeMarks() -> NSView {
        let string = NSMutableAttributedString()
        for (index, mark) in details.marks.enumerated() {
            if index > 0 { string.append(NSAttributedString(string: "    ")) }
            string.append(Self.symbolText(mark.symbolName, mark.text, color: .secondaryLabelColor))
        }
        let label = NSTextField(labelWithAttributedString: string)
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.preferredMaxLayoutWidth = Metrics.contentWidth
        label.lineBreakMode = .byWordWrapping
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        string.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: string.length))
        label.attributedStringValue = string
        return label
    }

    // MARK: Groups

    /// A group: a small title, with a quiet note at its trailing edge, over its rows.
    private func makeGroup(_ title: String, note: String? = nil, rows: [NSView], spacing: CGFloat = Metrics.rowSpacing) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        var titleRow: NSView = titleLabel
        if let note {
            let noteLabel = NSTextField(labelWithString: note)
            noteLabel.font = Metrics.small
            noteLabel.textColor = .tertiaryLabelColor
            noteLabel.alignment = .right
            noteLabel.lineBreakMode = .byTruncatingTail
            noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            noteLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let row = NSStackView(views: [titleLabel, noteLabel])
            row.distribution = .fill
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalToConstant: Metrics.contentWidth).isActive = true
            titleRow = row
        }
        let group = NSStackView(views: [titleRow] + rows)
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = spacing
        return group
    }

    /// What was said, each as a quote with who said it and when under it.
    private func makeQuotes() -> NSView {
        var rows: [NSView] = details.quotes.map { quote in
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
            text.preferredMaxLayoutWidth = Metrics.contentWidth - 13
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
        if let note = details.speechNote { rows.append(Self.quietLabel(note, width: Metrics.contentWidth)) }
        return makeGroup("What Was Said", note: details.quotes.isEmpty ? nil : details.reach, rows: rows, spacing: 10)
    }

    /// What was done, as a short timeline with the moment marked where it falls.
    private func makeTimeline() -> NSView {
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
            text.preferredMaxLayoutWidth = Metrics.contentWidth - Metrics.timeWidth - Metrics.symbolWidth - 12
            var lines: [NSView] = [text]
            if let detail = action.detail, !detail.isEmpty { lines.append(Self.quietLabel(detail, width: text.preferredMaxLayoutWidth)) }
            if let fullText = action.fullText { lines.append(makeShowAll(fullText)) }
            let column = NSStackView(views: lines)
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            rows.append(Self.timelineRow(time: Self.timeLabel(action.time), symbol: Self.symbolView(action.symbolName), content: column))
        }
        if details.actions.isEmpty {
            rows.append(Self.quietLabel("No clicks, keys or copies recorded", width: Metrics.contentWidth))
        } else if !marked {
            markMoment()
        }
        return makeGroup("What Was Done", note: details.actions.isEmpty ? nil : details.reach, rows: rows)
    }

    /// The text there was: from the app, in the picture, selected.
    private func makeTexts() -> NSView {
        let rows: [NSView] = details.texts.map { item in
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
            var lines: [NSView] = [first]
            if let detail = item.detail { lines.append(Self.quietLabel(detail, width: Metrics.contentWidth - Metrics.symbolWidth - 6)) }
            let column = NSStackView(views: lines)
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            let symbol = Self.symbolView(item.symbolName)
            symbol.translatesAutoresizingMaskIntoConstraints = false
            symbol.widthAnchor.constraint(equalToConstant: Metrics.symbolWidth).isActive = true
            let row = NSStackView(views: [symbol, column])
            row.alignment = .firstBaseline
            row.spacing = 6
            return row
        }
        return makeGroup("Text", rows: rows)
    }

    /// The other windows on screen, each with its app's icon.
    private func makeOtherWindows() -> NSView {
        let rows: [NSView] = details.otherWindows.map { window in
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
            row.widthAnchor.constraint(lessThanOrEqualToConstant: Metrics.contentWidth).isActive = true
            return row
        }
        return makeGroup("Other Windows", rows: rows, spacing: 6)
    }

    /// What could not be recorded then: present, but quiet.
    private func makeMissing() -> NSView {
        let rows: [NSView] = details.missing.map { missing in
            let text = NSMutableAttributedString(string: "\(missing.source): ", attributes: [.font: Metrics.small, .foregroundColor: NSColor.secondaryLabelColor])
            text.append(NSAttributedString(string: "\(missing.reason) · \(missing.since)", attributes: [
                .font: Metrics.small, .foregroundColor: NSColor.tertiaryLabelColor,
            ]))
            let label = NSTextField(labelWithAttributedString: text)
            label.cell?.wraps = true
            label.preferredMaxLayoutWidth = Metrics.contentWidth - Metrics.symbolWidth - 6
            let symbol = Self.symbolView("exclamationmark.circle", color: .tertiaryLabelColor)
            symbol.translatesAutoresizingMaskIntoConstraints = false
            symbol.widthAnchor.constraint(equalToConstant: Metrics.symbolWidth).isActive = true
            let row = NSStackView(views: [symbol, label])
            row.alignment = .firstBaseline
            row.spacing = 6
            return row
        }
        return makeGroup("Not Recorded", rows: rows, spacing: 4)
    }

    /// The rest of the record, hidden until asked for, as Get Info's sections are.
    private func makeDetails() -> NSView {
        detailsButton.setButtonType(.pushOnPushOff)
        detailsButton.bezelStyle = .disclosure
        detailsButton.title = ""
        detailsButton.state = .off
        detailsButton.target = self
        detailsButton.action = #selector(toggleDetails)
        let title = NSButton(title: "Details", target: self, action: #selector(toggleDetailsFromTitle))
        title.isBordered = false
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        title.contentTintColor = .secondaryLabelColor
        let toggle = NSStackView(views: [detailsButton, title])
        toggle.spacing = 0

        detailsGrid.rowSpacing = 6
        detailsGrid.columnSpacing = 8
        let valueWidth = Metrics.contentWidth - Metrics.detailsLabelWidth - 8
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
            detailsGrid.addRow(with: [label, column])
        }
        if detailsGrid.numberOfRows > 0 {
            detailsGrid.column(at: 0).width = Metrics.detailsLabelWidth
            detailsGrid.column(at: 0).xPlacement = .trailing
            detailsGrid.rowAlignment = .firstBaseline
        }
        detailsGrid.isHidden = true
        let group = NSStackView(views: [toggle, detailsGrid])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 8
        return group
    }

    @objc private func toggleDetailsFromTitle() {
        detailsButton.state = detailsButton.state == .on ? .off : .on
        toggleDetails()
    }

    @objc private func toggleDetails() {
        detailsGrid.isHidden = detailsButton.state == .off
        fitHeight()
    }

    /// Opens or closes the details, for tests and previews.
    func showDetails(_ isShown: Bool) {
        detailsButton.state = isShown ? .on : .off
        toggleDetails()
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
