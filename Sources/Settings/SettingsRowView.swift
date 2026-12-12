import AppKit

/// One row of a group in Settings: a title, a note under it, and at the trailing edge the
/// control the row's declaration names. Every pane's rows are this view.
final class SettingsRowView: NSView, NSTextFieldDelegate {
    /// The least height of a row: one line of text with the tallest control beside it.
    static let minimumHeight: CGFloat = 38
    /// The space between a row's content and the edges of its group.
    static let inset: CGFloat = 10
    private static let lineHeight: CGFloat = 24

    let row: SettingsPage.Row
    /// Called after the row stored a text, so that what depends on it is read again.
    var onCommit: () -> Void = {}

    private let symbol = NSImageView()
    private let titleLabel: NSTextField
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let mark = SettingsFillView(fill: NSColor.selectedContentBackgroundColor.withAlphaComponent(0.3))
    private(set) var toggle: NSSwitch?
    private(set) var popUp: NSPopUpButton?
    private(set) var button: NSButton?
    private(set) var recorder: ShortcutRecorderButton?
    private(set) var field: NSTextField?
    private var valueTask: Task<Void, Never>?
    /// The view of the app's own under the title.
    private(set) var content: NSView?

    /// What the row says, for tests.
    private(set) var statusText = ""
    var noteText: String { noteLabel.stringValue }
    var valueText: String { valueLabel.stringValue }

    init(row: SettingsPage.Row) {
        self.row = row
        titleLabel = row.isCode ? NSTextField(labelWithString: row.title) : NSTextField(wrappingLabelWithString: row.title)
        super.init(frame: .zero)
        setAccessibilityIdentifier(row.id)

        mark.alphaValue = 0
        mark.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mark)

        titleLabel.isSelectable = row.isCode
        titleLabel.toolTip = row.toolTip
        if row.isCode {
            titleLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            titleLabel.lineBreakMode = .byTruncatingMiddle
        }
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        symbol.setContentHuggingPriority(.required, for: .horizontal)

        let line = NSStackView()
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = 8
        line.translatesAutoresizingMaskIntoConstraints = false
        var leading: [NSView] = []
        var trailing: [NSView] = []
        if let symbol = row.symbol {
            self.symbol.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)
            self.symbol.contentTintColor = symbol.color
            leading.append(self.symbol)
        }
        var below: NSView?
        switch row.control {
        case .none:
            break
        case .toggle:
            let toggle = NSSwitch()
            toggle.controlSize = .mini
            toggle.target = self
            toggle.action = #selector(toggleChanged)
            toggle.setAccessibilityLabel(row.title)
            self.toggle = toggle
            trailing.append(toggle)
        case .popUp(let options, _, _):
            let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
            popUp.addItems(withTitles: options)
            popUp.target = self
            popUp.action = #selector(popUpChanged)
            popUp.setAccessibilityLabel(row.title)
            self.popUp = popUp
            trailing.append(popUp)
        case .value:
            trailing.append(valueLabel)
        case .button(let title, let isDestructive, _):
            let button = NSButton(title: title, target: self, action: #selector(buttonPressed))
            button.hasDestructiveAction = isDestructive
            button.setAccessibilityLabel(row.isCode ? title : "\(row.title), \(title)")
            self.button = button
            trailing.append(button)
        case .shortcut(let get, let set, _):
            let recorder = ShortcutRecorderButton(shortcut: get(), onChange: set)
            recorder.setAccessibilityLabel(row.title)
            let restore = NSButton(title: "Restore Default", target: self, action: #selector(restoreDefault))
            restore.setAccessibilityLabel("\(row.title), Restore Default")
            self.recorder = recorder
            button = restore
            trailing += [recorder, restore]
        case .textField(let value, let placeholder, _):
            let field = NSTextField(string: value)
            field.placeholderString = placeholder
            field.delegate = self
            field.setAccessibilityLabel("Name, \(row.title)")
            field.widthAnchor.constraint(equalToConstant: 170).isActive = true
            self.field = field
            trailing.append(field)
        case .status:
            leading.append(symbol)
            let button = NSButton(title: "", target: self, action: #selector(buttonPressed))
            self.button = button
            trailing.append(button)
        case .view(let make):
            below = make()
            content = below
        }
        leading.append(titleLabel)
        for view in leading { line.addView(view, in: .leading) }
        for view in trailing { line.addView(view, in: .trailing) }
        // Whoever presses a row's control by name finds it by the row's identifier.
        (toggle ?? popUp ?? field ?? recorder ?? button)?.setAccessibilityIdentifier(row.id)
        addSubview(line)

        noteLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.isSelectable = false
        var constraints = [
            mark.topAnchor.constraint(equalTo: topAnchor), mark.bottomAnchor.constraint(equalTo: bottomAnchor),
            mark.leadingAnchor.constraint(equalTo: leadingAnchor), mark.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.topAnchor.constraint(equalTo: topAnchor, constant: (Self.minimumHeight - Self.lineHeight) / 2),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.lineHeight),
        ]
        var last: NSView = line
        // What is under the title begins where the title does, after a symbol.
        for (view, gap) in [(row.note() == nil ? nil : noteLabel, 0), (below, 6)] {
            guard let view else { continue }
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            constraints += [
                view.topAnchor.constraint(equalTo: last.bottomAnchor, constant: CGFloat(gap)),
                view.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            ]
            last = view
        }
        let bottomInset = (Self.minimumHeight - Self.lineHeight) / 2 + (last === line ? 0 : 3)
        constraints.append(bottomAnchor.constraint(equalTo: last.bottomAnchor, constant: bottomInset))
        NSLayoutConstraint.activate(constraints)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit { valueTask?.cancel() }

    /// Tells the row that its pane is about to be shown, or is no longer.
    func paneWillAppear() { (content as? any SettingsRowContent)?.paneWillAppear() }
    func paneDidDisappear() { (content as? any SettingsRowContent)?.paneDidDisappear() }

    /// Reads what the row shows again from what it stands for.
    func refresh() {
        if let note = row.note() { noteLabel.stringValue = note }
        switch row.control {
        case .toggle(let isOn, _):
            toggle?.state = isOn() ? .on : .off
        case .popUp(_, let selection, _):
            popUp?.selectItem(at: selection())
        case .value(let read):
            valueTask?.cancel()
            valueTask = Task { [weak self] in
                let value = await read()
                guard !Task.isCancelled else { return }
                self?.valueLabel.stringValue = value
            }
        case .shortcut(let get, _, _):
            recorder?.shortcut = get()
        case .status(let read, _):
            let status = read()
            statusText = status.text
            // The state follows the title in its line, and goes to the next line with it
            // where the title is long.
            let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let text = NSMutableAttributedString(string: row.title, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
            text.append(NSAttributedString(string: "  " + status.text, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
            titleLabel.attributedStringValue = text
            symbol.image = NSImage(systemSymbolName: status.isGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", accessibilityDescription: nil)
            symbol.contentTintColor = status.isGood ? .systemGreen : .systemOrange
            button?.title = status.buttonTitle
            button?.setAccessibilityLabel("\(row.title), \(status.buttonTitle)")
        case .none, .button, .textField, .view:
            break
        }
    }

    /// Marks the row as the one that was looked for: filled with the selection's colour for
    /// a moment.
    func flash() { mark.flash() }

    // MARK: - Actions

    @objc private func toggleChanged() {
        guard case .toggle(_, let set) = row.control, let toggle else { return }
        set(toggle.state == .on, self)
        refresh()
    }

    @objc private func popUpChanged() {
        guard case .popUp(_, _, let select) = row.control, let popUp else { return }
        select(popUp.indexOfSelectedItem, self) { [weak self] in self?.refresh() }
    }

    @objc private func buttonPressed() {
        switch row.control {
        case .button(_, _, let action): action(self)
        case .status(_, let action): action()
        default: break
        }
    }

    @objc private func restoreDefault() {
        guard case .shortcut(_, let set, let defaultShortcut) = row.control else { return }
        recorder?.shortcut = defaultShortcut
        set(defaultShortcut)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard case .textField(let value, _, let commit) = row.control, let field else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != value else { return }
        Task { [onCommit] in
            await commit(text)
            onCommit()
        }
    }
}
