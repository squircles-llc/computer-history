import AppKit

/// One row of a group in Settings: a title with a note under it in one column, and at the
/// trailing edge, on the title's line, the control the row's declaration names. The note
/// wraps before the control. Every pane's rows are this view.
final class SettingsRowView: NSView, NSTextFieldDelegate {
    /// The least height of a row: one line of text with the tallest control beside it.
    static let minimumHeight: CGFloat = 38
    /// The space between a row's content and the edges of its group.
    static let inset: CGFloat = 10
    /// The height of the title's line, and the space over a row's title and under the last
    /// thing in its column: one line of title makes the least height.
    private static let titleHeight: CGFloat = 16
    private static let edge = (minimumHeight - titleHeight) / 2
    /// The space between the title and the note under it.
    private static let noteGap: CGFloat = 2
    /// The empty space after the chevrons of a pop-up button without a bezel.
    private static let popUpMargin: CGFloat = 6
    /// The least space under the controls.
    private static let controlEdge: CGFloat = 7

    let row: SettingsPage.Row
    /// Called after the row stored a text, so that what depends on it is read again.
    var onCommit: () -> Void = {}

    /// The views a row has only when its declaration needs them.
    private lazy var symbol = NSImageView()
    private let titleLabel: NSTextField
    private lazy var noteLabel: NSTextField = {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        return label
    }()
    private lazy var valueLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.textColor = .secondaryLabelColor
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }()
    /// The fill that marks the row for a moment; made when the row is first marked.
    private var mark: SettingsFillView?
    private let hasNote: Bool
    private(set) var noteButton: NSButton?
    /// Holds the row's bottom edge under what is under the title; less while nothing is there.
    /// The controls at the trailing edge, at the middle of the title's line.
    private(set) var controls: NSStackView?
    /// The frames of the title and of the note, in the row, for tests.
    var titleFrame: NSRect { frame(of: titleLabel) }
    var noteFrame: NSRect { hasNote && !noteLabel.isHidden ? frame(of: noteLabel) : .zero }
    private func frame(of label: NSTextField) -> NSRect { convert(label.alignmentRect(forFrame: label.frame), from: label.superview) }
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
    var noteText: String { hasNote ? noteLabel.stringValue : "" }
    private(set) var valueText = ""

    init(row: SettingsPage.Row) {
        self.row = row
        hasNote = row.noteVaries || row.note() != nil
        titleLabel = row.isCode ? NSTextField(labelWithString: row.title) : NSTextField(wrappingLabelWithString: row.title)
        super.init(frame: .zero)
        setAccessibilityIdentifier(row.id)

        titleLabel.isSelectable = row.isCode
        titleLabel.toolTip = row.toolTip
        if row.isCode {
            titleLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            titleLabel.lineBreakMode = .byTruncatingMiddle
        }
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var hasSymbol = false
        var trailing: [NSView] = []
        if let symbol = row.symbol {
            show(symbolName: symbol.name, color: symbol.color)
            hasSymbol = true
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
            // As in a form of System Settings: the value and the chevrons without a bezel.
            let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
            popUp.isBordered = false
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
            button.setAccessibilityLabel(row.isCode ? title : Self.label(of: title, in: row))
            self.button = button
            trailing.append(button)
        case .shortcut(let get, let set, _):
            let recorder = ShortcutRecorderButton(shortcut: get(), onChange: set)
            recorder.setAccessibilityLabel(row.title)
            let restoreTitle = String(localized: "Restore Default", comment: "In Settings, Shortcuts: a button that sets a keyboard shortcut back to the one the app comes with.")
            let restore = NSButton(title: restoreTitle, target: self, action: #selector(restoreDefault))
            restore.setAccessibilityLabel(Self.label(of: restoreTitle, in: row))
            self.recorder = recorder
            button = restore
            trailing += [recorder, restore]
        case .textField(let value, let placeholder, _):
            let field = NSTextField(string: value)
            field.placeholderString = placeholder
            field.delegate = self
            field.setAccessibilityLabel(String(localized: "Name, \(row.title)", comment: "In Settings, Devices: the VoiceOver label of the field for the name the user gives a device. The placeholder is what the device is, such as iPhone."))
            field.widthAnchor.constraint(equalToConstant: 170).isActive = true
            self.field = field
            trailing.append(field)
        case .status:
            hasSymbol = true
            let button = NSButton(title: "", target: self, action: #selector(buttonPressed))
            self.button = button
            trailing.append(button)
        case .view(let make):
            below = make()
            content = below
        }
        // Whoever presses a row's control by name finds it by the row's identifier.
        (toggle ?? popUp ?? field ?? recorder ?? button)?.setAccessibilityIdentifier(row.id)

        // The title with what is said under it, in one column that ends before the controls.
        var under: [NSView] = [titleLabel]
        if hasNote { under.append(noteLabel) }
        if row.noteButton != nil {
            let button = NSButton(title: "", target: self, action: #selector(noteButtonPressed))
            button.controlSize = .small
            noteButton = button
            under.append(button)
        }
        if let below { under.append(below) }
        let column = NSStackView(views: under)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = Self.noteGap
        if hasNote { column.setCustomSpacing(6, after: noteLabel) }
        if !hasNote, below != nil { column.setCustomSpacing(4, after: titleLabel) }
        column.translatesAutoresizingMaskIntoConstraints = false
        column.setHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(column)
        // The line of the title: a symbol before it and the controls after it stand at its middle.
        var constraints = [
            column.topAnchor.constraint(equalTo: topAnchor, constant: Self.edge),
            bottomAnchor.constraint(equalTo: column.bottomAnchor, constant: Self.edge),
            titleLabel.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor),
        ]
        for view in under where view !== titleLabel && !(view is NSButton) { constraints.append(view.widthAnchor.constraint(equalTo: column.widthAnchor)) }
        if hasSymbol {
            symbol.translatesAutoresizingMaskIntoConstraints = false
            symbol.setContentHuggingPriority(.required, for: .horizontal)
            symbol.setContentCompressionResistancePriority(.required, for: .horizontal)
            addSubview(symbol)
            constraints += [
                symbol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
                symbol.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.minimumHeight / 2),
                column.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: 8),
            ]
        } else {
            constraints.append(column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset))
        }
        if trailing.isEmpty {
            constraints.append(column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset))
        } else {
            let controls = NSStackView(views: trailing)
            controls.orientation = .horizontal
            controls.alignment = .centerY
            controls.spacing = 8
            controls.translatesAutoresizingMaskIntoConstraints = false
            controls.setHuggingPriority(.required, for: .horizontal)
            for view in trailing {
                view.setContentCompressionResistancePriority(.required, for: .horizontal)
                view.setContentHuggingPriority(.required, for: .horizontal)
            }
            addSubview(controls)
            self.controls = controls
            constraints += [
                // A pop-up button without a bezel keeps the bezel's margin after its chevrons.
                controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset + (popUp == nil ? 0 : Self.popUpMargin)),
                controls.leadingAnchor.constraint(greaterThanOrEqualTo: column.trailingAnchor, constant: 8),
                controls.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.minimumHeight / 2),
                bottomAnchor.constraint(greaterThanOrEqualTo: controls.bottomAnchor, constant: Self.controlEdge),
            ]
            // The column takes the width the controls leave.
            let fill = column.trailingAnchor.constraint(equalTo: controls.leadingAnchor, constant: -8)
            fill.priority = .defaultHigh
            constraints.append(fill)
        }
        NSLayoutConstraint.activate(constraints)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit { valueTask?.cancel() }

    /// What VoiceOver says for a button of a row: the row, then the button, as the row's
    /// label is not read with the button.
    private static func label(of button: String, in row: SettingsPage.Row) -> String {
        String(
            localized: "settings.rowButton", defaultValue: "\(row.title), \(button)",
            comment: "In Settings, the VoiceOver label of a button in a row: the first placeholder is the row's label, the second the button's title, such as “Disk Space Used, Delete…”."
        )
    }

    /// Tells the row that its pane is about to be shown, or is no longer.
    func paneWillAppear() { (content as? any SettingsRowContent)?.paneWillAppear() }
    func paneDidDisappear() { (content as? any SettingsRowContent)?.paneDidDisappear() }

    /// Reads what the row shows again from what it stands for.
    func refresh() {
        let note = row.note()
        if hasNote {
            noteLabel.stringValue = note ?? ""
            noteLabel.isHidden = note == nil
        }
        if let noteButton, let declared = row.noteButton {
            noteButton.title = declared.title()
            noteButton.isHidden = note == nil
        }
        let isEnabled = row.isEnabled()
        for control in [toggle, popUp, button, recorder, field] as [NSControl?] { control?.isEnabled = isEnabled }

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
                self?.valueText = value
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
            // The warning is the system's: the symbol carries its colours itself.
            show(symbolName: status.isGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", color: status.isGood ? .systemGreen : nil)
            button?.title = status.buttonTitle
            button?.setAccessibilityLabel(Self.label(of: status.buttonTitle, in: row))
        case .none, .button, .textField, .view:
            break
        }
    }

    /// Shows a symbol in a colour, or in its own colours (its multicolour rendering) where
    /// none is given.
    private func show(symbolName: String, color: NSColor?) {
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        symbol.image = color == nil ? image?.withSymbolConfiguration(.preferringMulticolor()) : image
        symbol.contentTintColor = color
    }

    /// Marks the row as the one that was looked for: filled with the selection's colour for
    /// a moment.
    func flash(motion: Motion, clock: any Clock<Duration>) {
        let mark = mark ?? {
            let mark = SettingsFillView(fill: NSColor.selectedContentBackgroundColor.withAlphaComponent(0.3))
            mark.alphaValue = 0
            mark.frame = bounds
            mark.autoresizingMask = [.width, .height]
            addSubview(mark, positioned: .below, relativeTo: nil)
            self.mark = mark
            return mark
        }()
        mark.flash(motion: motion, clock: clock)
    }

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

    @objc private func noteButtonPressed() { row.noteButton?.action() }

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
