import AppKit

/// The contents of the moment's info popover: everything recorded about the moment the
/// timeline shows, in sections, with a page for reading a text in full.
final class MomentInfoViewController: NSViewController {
    private let details: MomentDescription
    private let infoScrollView = NSScrollView()
    private let textPage = NSView()
    private let textTitle = NSTextField(labelWithString: "")
    private let textView = NSTextView()

    private enum Metrics {
        static let width: CGFloat = 380
        static let maximumHeight: CGFloat = 560
        static let padding: CGFloat = 16
        static let labelWidth: CGFloat = 104
        static let sectionSpacing: CGFloat = 12
        static let rowSpacing: CGFloat = 6
    }

    init(details: MomentDescription) {
        self.details = details
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView()
        let content = FlippedView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.sectionSpacing
        stack.edgeInsets = NSEdgeInsets(top: Metrics.padding, left: Metrics.padding, bottom: Metrics.padding, right: Metrics.padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, section) in details.sections.enumerated() {
            if index > 0 {
                let separator = NSBox()
                separator.boxType = .separator
                stack.addArrangedSubview(separator)
                separator.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * Metrics.padding).isActive = true
            }
            stack.addArrangedSubview(makeSection(section))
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

        // The popover is as tall as the info, up to a limit beyond which the info scrolls.
        let height = min(stack.fittingSize.height, Metrics.maximumHeight)
        root.addSubview(infoScrollView)
        makeTextPage()
        textPage.isHidden = true
        root.addSubview(textPage)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Metrics.width),
            root.heightAnchor.constraint(equalToConstant: height),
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
        preferredContentSize = NSSize(width: Metrics.width, height: height)
    }

    /// A section: its title, an optional note, and a two-column grid of labels and values.
    private func makeSection(_ section: MomentDescription.Section) -> NSView {
        let title = NSTextField(labelWithString: section.title)
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        var views: [NSView] = [title]
        if let note = section.note {
            views.append(Self.quietLabel(note))
        }
        let grid = NSGridView()
        grid.rowSpacing = Metrics.rowSpacing
        grid.columnSpacing = 8
        for row in section.rows {
            let label = NSTextField(wrappingLabelWithString: row.label)
            label.isSelectable = false
            label.preferredMaxLayoutWidth = Metrics.labelWidth
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            grid.addRow(with: [label, makeValue(row)])
        }
        if grid.numberOfRows > 0 {
            grid.column(at: 0).width = Metrics.labelWidth
            grid.column(at: 0).xPlacement = .trailing
            grid.rowAlignment = .firstBaseline
            views.append(grid)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.rowSpacing
        return stack
    }

    private func makeValue(_ row: MomentDescription.Row) -> NSView {
        let width = Metrics.width - 2 * Metrics.padding - Metrics.labelWidth - 8
        let value = NSTextField(wrappingLabelWithString: row.value)
        value.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        value.isSelectable = true
        value.preferredMaxLayoutWidth = width
        value.lineBreakMode = .byCharWrapping
        var views: [NSView] = [value]
        if let detail = row.detail, !detail.isEmpty {
            let label = Self.quietLabel(detail)
            label.preferredMaxLayoutWidth = width
            views.append(label)
        }
        if let fullText = row.fullText {
            // A link in the run of the text, as Settings shows "Show All".
            let button = ShowTextButton(title: "", target: self, action: #selector(showText(_:)))
            button.fullText = fullText
            button.isBordered = false
            button.attributedTitle = NSAttributedString(string: "Show All", attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.linkColor,
            ])
            // The button's title is inset from its edge; the link lines up with the text above it.
            let holder = NSView()
            button.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(button)
            NSLayoutConstraint.activate([
                button.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: -Self.linkInset(of: button)),
                button.topAnchor.constraint(equalTo: holder.topAnchor),
                button.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                holder.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            ])
            views.append(holder)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        return stack
    }

    /// How far a borderless button's title stands in from the button's left edge: the
    /// button centers its title in a width a little larger than the title's.
    private static func linkInset(of button: NSButton) -> CGFloat {
        (button.intrinsicContentSize.width - button.attributedTitle.size().width) / 2
    }

    private static func quietLabel(_ string: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .tertiaryLabelColor
        label.isSelectable = false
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
        textView.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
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

    /// Opens the text of a row, for tests and previews.
    func showFullText(of row: MomentDescription.Row) {
        let button = ShowTextButton()
        button.fullText = row.fullText
        showText(button)
    }
}

/// A button that carries the text it shows.
private final class ShowTextButton: NSButton {
    var fullText: MomentDescription.FullText?
}
