import AppKit

/// One row of a group in Settings: a title with a note under it in one column, and at the
/// trailing edge, on the title's line, the control the row's declaration names, or what the
/// app reads of the row's thing: its state in words, its progress, and the buttons that act
/// on it now. The note wraps before the control. Every pane's rows are this view.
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
    /// The least space under the controls.
    private static let controlEdge: CGFloat = 7

    let row: SettingsPage.Row
    /// Called after the row stored a text, so that what depends on it is read again.
    var onCommit: () -> Void = {}
    private var editError: String?
    private var lastSaved: String?
    private var editRevision = 0
    private(set) var saving: Task<Void, Never>?
    var hasUncommittedText: Bool { editError != nil || saving != nil || field?.currentEditor() != nil }

    /// The views a row has only when its declaration needs them.
    /// The symbol or circle of a row's state.
    private(set) lazy var status = SettingsStatusButton()
    private let titleLabel: NSTextField
    private lazy var noteLabel: NSTextField = {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        return label
    }()
    private lazy var valueLabel: NSTextField = {
        let label = SettingsValueLabel(labelWithString: "")
        label.textColor = .secondaryLabelColor
        // A count that changes keeps its width, so nothing beside it moves.
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }()
    /// The fill that marks the row for a moment; made when the row is first marked.
    private var mark: SettingsFillView?
    private let column = NSStackView()
    private let hasNote: Bool
    /// The controls at the trailing edge, at the middle of the title's line.
    private(set) var controls: NSStackView?
    /// The frames of the title and of the note, in the row, for tests.
    var titleFrame: NSRect { frame(of: titleLabel) }
    var titleText: String { titleLabel.stringValue }
    var titleColor: NSColor? { titleLabel.textColor }
    var noteFrame: NSRect { hasNote && !noteLabel.isHidden ? frame(of: noteLabel) : .zero }
    /// The frame of the words of a row's state.
    var valueFrame: NSRect { valueLabel.isHidden ? .zero : frame(of: valueLabel) }
    private func frame(of label: NSTextField) -> NSRect { convert(label.alignmentRect(forFrame: label.frame), from: label.superview) }
    private(set) var toggle: NSSwitch?
    private(set) var popUp: NSPopUpButton?
    private(set) var button: NSButton?
    private(set) var recorder: KeyboardShortcuts.RecorderCocoa?
    /// The symbol button beside a recorder that puts the app's own shortcut back.
    private(set) var restore: NSButton?
    /// The chevron of a row that opens a page.
    private(set) var chevron: NSImageView?
    /// Opens the page a row names; the window's own way unless a test gives another.
    var openPage: (SettingsDestination, String, NSView) -> Void = { destination, title, view in
        (view.window?.windowController as? SettingsWindowController)?.open(destination, title: title)
    }
    /// Opens a website; the system's way unless a test gives another.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private(set) var field: SettingsValueField?
    /// How far the work of a row's state has come.
    private(set) var progress: NSProgressIndicator?
    /// The buttons of a row's state, as many as any state of the row has.
    private(set) var actionButtons: [NSButton] = []
    private var actions: [SettingsPage.Action] = []
    /// The width of the spinner of a row's state.
    private static let circleWidth: CGFloat = 16
    /// The gap between the controls at a row's trailing edge: a status, a value, a spinner and
    /// each button. It is what System Settings' grouped form leaves between them, measured
    /// on a form the system draws.
    static let controlGap: CGFloat = 10
    /// The gap between a state's symbol and the value it qualifies, which read as one.
    static let symbolGap: CGFloat = 4
    private(set) var valueTask: Task<Void, Never>?
    /// The view of the app's own under the title.
    private(set) var content: NSView?
    /// The looks to choose between, under the title.
    private(set) var pictures: SettingsPictureChoice?

    /// What the row says, for tests.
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

        var trailing: [NSView] = []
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
            // As in a grouped form of System Settings.
            let popUp = SettingsPopUpButton(options: options)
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
        case .shortcut(let name, let changed):
            let recorder = KeyboardShortcuts.RecorderCocoa(for: name) { [weak self] _ in
                self?.refresh()
                changed()
            }
            recorder.setAccessibilityLabel(row.title)
            let restoreTitle = String(localized: "Restore Default", comment: "In Settings, Shortcuts: the help tag and VoiceOver label of the button with an arrow that turns back, beside a keyboard shortcut, which sets the shortcut back to the one the app comes with.")
            let restore = NSButton(image: NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil) ?? NSImage(), target: self, action: #selector(restoreDefault))
            restore.title = ""
            // The system's bordered button, filled, in the round shape and at the height of
            // the recorder beside it: one pair of controls, not a stray glyph.
            restore.bezelStyle = .push
            restore.borderShape = .circle
            restore.toolTip = restoreTitle
            restore.setAccessibilityLabel(Self.label(of: restoreTitle, in: row))
            self.recorder = recorder
            self.restore = restore
            trailing += [recorder, restore]
        case .subpage:
            // The whole row opens its page, as a row with a chevron does in System Settings.
            let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.forward", accessibilityDescription: nil) ?? NSImage())
            chevron.symbolConfiguration = .init(pointSize: NSFont.systemFontSize, weight: .semibold, scale: .small)
            chevron.contentTintColor = .tertiaryLabelColor
            self.chevron = chevron
            trailing += [valueLabel, chevron]
            addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openSubpage)))
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(row.title)
        case .link(let url):
            let link = NSButton(title: url.host() ?? url.absoluteString, target: self, action: #selector(openLink))
            link.isBordered = false
            link.contentTintColor = .linkColor
            link.toolTip = url.absoluteString
            link.setAccessibilityRole(.link)
            link.setAccessibilityLabel(Self.label(of: url.host() ?? url.absoluteString, in: row))
            self.button = link
            trailing.append(link)
        case .textField(let value, let placeholder, _):
            let field = SettingsValueField(string: value)
            field.placeholderString = placeholder
            field.delegate = self
            field.setAccessibilityLabel(String(localized: "Name, \(row.title)", comment: "In Settings, Devices: the VoiceOver label of the field for the name the user gives a device. The placeholder is what the device is, such as iPhone."))
            self.field = field
            trailing.append(field)
        case .state(let read):
            // Every part a state of the row can have; `refresh` shows those of the state now.
            let progress = NSProgressIndicator()
            progress.style = .spinning
            progress.controlSize = .small
            progress.isIndeterminate = true
            self.progress = progress
            actionButtons = (0..<max(read().actions.count, 2)).map { index in
                let button = NSButton(title: "", target: self, action: #selector(actionPressed))
                button.tag = index
                return button
            }
            // One line at the row's own trailing edge, as System Settings draws it: the symbol
            // right before the value it qualifies, then progress, then the buttons.
            trailing += [status, valueLabel, progress] + actionButtons
        case .progress:
            // Insert the bar only when the first count is available.
            break
        case .view(let make):
            below = make()
            content = below
        case .pictures(let options, _, let select):
            let pictures = SettingsPictureChoice(id: row.id, title: row.title, options: options, select: select)
            self.pictures = pictures
            below = pictures
        }
        // Whoever presses a row's control by name finds it by the row's identifier.
        (toggle ?? popUp ?? field ?? recorder ?? button ?? actionButtons.first)?.setAccessibilityIdentifier(row.id)

        // The title with what is said under it, in one column that ends before the controls.
        var under: [NSView] = [titleLabel]
        if hasNote { under.append(noteLabel) }
        if let below { under.append(below) }
        for view in under { column.addArrangedSubview(view) }
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = Self.noteGap
        if hasNote { column.setCustomSpacing(pictures == nil ? 6 : 8, after: noteLabel) }
        if !hasNote, below != nil { column.setCustomSpacing(4, after: titleLabel) }
        if case .progress = row.control { column.setCustomSpacing(6, after: titleLabel) }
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
        if let image = row.image {
            let symbol = NSImageView()
            symbol.setAccessibilityElement(false)
            symbol.translatesAutoresizingMaskIntoConstraints = false
            addSubview(symbol)
            constraints += [
                symbol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
                column.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: 8),
            ]
            switch image {
            case .symbol(let name):
                symbol.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.preferringMulticolor())
                symbol.setContentHuggingPriority(.required, for: .horizontal)
                symbol.setContentCompressionResistancePriority(.required, for: .horizontal)
                constraints.append(symbol.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.minimumHeight / 2))
            case .icon(let make):
                symbol.image = make()
                symbol.imageScaling = .scaleProportionallyUpOrDown
                constraints += [
                    symbol.widthAnchor.constraint(equalToConstant: 24), symbol.heightAnchor.constraint(equalTo: symbol.widthAnchor),
                    symbol.centerYAnchor.constraint(equalTo: column.centerYAnchor),
                ]
            }
        } else {
            constraints.append(column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset))
        }
        if trailing.isEmpty {
            constraints.append(column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset))
        } else {
            // One line that hugs the row's trailing edge, as wide as what it holds.
            let controls = NSStackView()
            for view in trailing { controls.addView(view, in: .trailing) }
            controls.orientation = .horizontal
            controls.alignment = .centerY
            controls.spacing = Self.controlGap
            controls.translatesAutoresizingMaskIntoConstraints = false
            controls.setHuggingPriority(.required, for: .horizontal)
            for view in trailing {
                view.setContentCompressionResistancePriority(.required, for: .horizontal)
                view.setContentHuggingPriority(.required, for: .horizontal)
            }
            if let field {
                // A long name is cut short at half the row.
                field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                constraints.append(field.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.5))
            }
            if let progress {
                constraints.append(progress.widthAnchor.constraint(equalToConstant: Self.circleWidth))
            }
            if let recorder, let restore {
                constraints += [restore.heightAnchor.constraint(equalTo: recorder.heightAnchor), restore.widthAnchor.constraint(equalTo: restore.heightAnchor)]
            }
            addSubview(controls)
            self.controls = controls
            constraints += [
                controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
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
        let note = editError ?? row.note()
        if hasNote {
            noteLabel.stringValue = note ?? ""
            noteLabel.isHidden = note == nil
            toggle?.setAccessibilityHelp(note)
        }
        let isEnabled = row.isEnabled()
        for control in [toggle, popUp, button, recorder, field] + actionButtons as [NSControl?] { control?.isEnabled = isEnabled }
        pictures?.isEnabled = isEnabled
        // A dimmed row's words are dimmed with its control, as in System Settings, since a
        // switch that is on changes little when it is dimmed.
        titleLabel.textColor = isEnabled ? .labelColor : .disabledControlTextColor
        if hasNote { noteLabel.textColor = isEnabled ? .secondaryLabelColor : .tertiaryLabelColor }
        if let chevron {
            chevron.contentTintColor = isEnabled ? .tertiaryLabelColor : .quaternaryLabelColor
            setAccessibilityEnabled(isEnabled)
        }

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
        case .shortcut(let name, _):
            // Dimmed rather than hidden while the shortcut is the app's own, so that the
            // recorder keeps its place.
            restore?.isEnabled = isEnabled && KeyboardShortcuts.getShortcut(for: name) != name.initialShortcut
        case .state(let read):
            let state = read()
            switch (state.showsWarning, state.progress) {
            case (_, .circle(let fraction)): status.show(fraction: fraction, isPaused: false, reason: state.reason)
            case (_, .paused(let fraction)): status.show(fraction: fraction, isPaused: true, reason: state.reason)
            case (true, _): status.showWarning(reason: state.reason)
            default: status.clear()
            }
            status.isHidden = !status.isShowing
            status.setAccessibilityIdentifier(row.id + ".status")
            valueText = state.value ?? ""
            valueLabel.stringValue = valueText
            valueLabel.isHidden = state.value == nil
            // A hidden view leaves the line, and the gap after the symbol is the one to what follows.
            controls?.setCustomSpacing(valueLabel.isHidden ? Self.controlGap : Self.symbolGap, after: status)
            if let progress {
                // The spinner of work whose end cannot be told; a circle that fills is the status's.
                if case .spinning(let label) = state.progress {
                    progress.isHidden = false
                    progress.setAccessibilityLabel(label)
                    progress.startAnimation(nil)
                } else {
                    progress.isHidden = true
                    progress.stopAnimation(nil)
                }
            }
            actions = state.actions
            for (index, button) in actionButtons.enumerated() {
                button.isHidden = index >= actions.count
                guard index < actions.count else { continue }
                button.title = actions[index].title
                button.hasDestructiveAction = actions[index].isDestructive
                button.isEnabled = isEnabled && actions[index].isEnabled
                button.setAccessibilityLabel(Self.label(of: actions[index].title, in: row))
            }
        case .progress(let read):
            let (text, fraction) = read()
            titleLabel.stringValue = text
            valueText = text
            guard let fraction else {
                progress?.removeFromSuperview()
                progress = nil
                return
            }
            if let progress {
                progress.doubleValue = fraction
            } else {
                // AppKit animates changes to a bar already in a window. Set its
                // first value before attaching it so only real changes animate.
                let bar = NSProgressIndicator()
                bar.style = .bar
                bar.controlSize = .small
                bar.isIndeterminate = false
                bar.maxValue = 1
                bar.doubleValue = fraction
                column.addArrangedSubview(bar)
                bar.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
                progress = bar
            }
        case .subpage(_, let value):
            let text = value()
            valueText = text ?? ""
            valueLabel.stringValue = valueText
            valueLabel.isHidden = text == nil
        case .pictures(_, let selection, _):
            pictures?.selectedIndex = selection()
        case .none, .button, .textField, .view, .link:
            break
        }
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

    @objc private func buttonPressed() {
        if case .button(_, _, let action) = row.control { action(self) }
    }

    @objc private func actionPressed(_ sender: NSButton) {
        guard sender.tag < actions.count else { return }
        actions[sender.tag].perform(self)
    }

    @objc private func openSubpage() {
        guard case .subpage(let subpage, _) = row.control, row.isEnabled() else { return }
        openPage(SettingsDestination(subpage.page, subpage: subpage), row.title, self)
    }

    override func accessibilityPerformPress() -> Bool {
        guard case .subpage = row.control else { return super.accessibilityPerformPress() }
        guard row.isEnabled() else { return false }
        openSubpage()
        return true
    }

    @objc private func openLink() {
        if case .link(let url) = row.control { openURL(url) }
    }

    @objc private func restoreDefault() {
        guard case .shortcut(let name, let changed) = row.control else { return }
        KeyboardShortcuts.reset(name)
        refresh()
        changed()
    }

    /// Escape puts the stored text back and ends the editing, as in a form of the system.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)), case .textField(let value, _, _) = row.control else { return false }
        editError = nil
        refresh()
        control.abortEditing()
        control.stringValue = lastSaved ?? value
        control.invalidateIntrinsicContentSize()
        window?.makeFirstResponder(nil)
        return true
    }

    func controlTextDidChange(_ notification: Notification) { field?.invalidateIntrinsicContentSize() }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard case .textField(let value, _, let commit) = row.control, let field else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard saving != nil || text != (lastSaved ?? value) else {
            editError = nil
            refresh()
            return
        }
        // Saving the original name again is a change if a different one is
        // still being written. Only the latest save may replace the field.
        editRevision += 1
        let revision = editRevision
        let previous = saving
        saving = Task { [self] in
            await previous?.value
            let error = await commit(text)
            if error == nil { lastSaved = text }
            guard revision == editRevision else { return }
            saving = nil
            editError = error
            if error == nil { onCommit() } else { refresh() }
        }
    }
}
