import AppKit

/// Settings' group for the offer to record audio: the checkbox that turns the offer on, the
/// apps the user answered "Don’t Suggest" for, with Remove and Remove All, and the sentence on
/// recording other people. While the checkbox is off, the list and its buttons are dimmed and
/// keep their apps.
final class AudioSuggestionSettingsView: NSStackView, NSTableViewDataSource, NSTableViewDelegate {
    private let preferences: Preferences
    let checkbox = NSButton(checkboxWithTitle: "Suggest recording audio when an app uses the microphone", target: nil, action: nil)
    private let listLabel = NSTextField(labelWithString: "Don’t suggest for:")
    let tableView = Table()
    private let emptyLabel = NSTextField(labelWithString: "No Apps")
    let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    let removeAllButton = NSButton(title: "Remove All", target: nil, action: nil)
    /// The apps in the list, by bundle identifier, sorted by name.
    private(set) var bundleIDs: [String] = []
    private var observer: (any NSObjectProtocol)?

    init(preferences: Preferences) {
        self.preferences = preferences
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        checkbox.target = self
        checkbox.action = #selector(checkboxDidChange)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("application"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.allowsMultipleSelection = true
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.onDelete = { [weak self] in self?.removeSelected() }
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.widthAnchor.constraint(equalToConstant: 300),
            scrollView.heightAnchor.constraint(equalToConstant: 96),
        ])
        removeButton.target = self
        removeButton.action = #selector(removeSelected)
        removeAllButton.target = self
        removeAllButton.action = #selector(removeAll)
        for button in [removeButton, removeAllButton] { button.controlSize = .small }
        let buttons = NSStackView(views: [removeButton, removeAllButton])
        buttons.spacing = 8
        let list = NSStackView(views: [listLabel, scrollView, buttons])
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        // Under the checkbox, at its title's leading edge, as a dependent setting is.
        list.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        // Over the list, not inside the scroll view, which lays out its own subviews.
        list.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
        ])

        let note = NSTextField(wrappingLabelWithString: "Make sure you follow the laws on recording other people that apply where you and they are.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 420
        setViews([checkbox, list, note], in: .top)
        setCustomSpacing(12, after: list)

        observer = NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        observer.map(NotificationCenter.default.removeObserver)
    }

    private func update() {
        let isOn = preferences.suggestsAudioRecording
        checkbox.state = isOn ? .on : .off
        let catalog = AppCatalog.shared
        let current = preferences.audioNotSuggestedBundleIDs.sorted {
            catalog.name(for: $0).localizedStandardCompare(catalog.name(for: $1)) == .orderedAscending
        }
        if current != bundleIDs {
            bundleIDs = current
            tableView.reloadData()
        }
        emptyLabel.isHidden = !bundleIDs.isEmpty
        listLabel.textColor = isOn ? .labelColor : .disabledControlTextColor
        tableView.isEnabled = isOn
        tableView.alphaValue = isOn ? 1 : 0.5
        emptyLabel.textColor = isOn ? .tertiaryLabelColor : .quaternaryLabelColor
        updateButtons()
    }

    private func updateButtons() {
        let isOn = preferences.suggestsAudioRecording
        removeButton.isEnabled = isOn && !tableView.selectedRowIndexes.isEmpty
        removeAllButton.isEnabled = isOn && !bundleIDs.isEmpty
    }

    @objc private func checkboxDidChange() {
        preferences.suggestsAudioRecording = checkbox.state == .on
    }

    @objc private func removeSelected() {
        guard preferences.suggestsAudioRecording else { return }
        let removed = tableView.selectedRowIndexes.map { bundleIDs[$0] }
        guard !removed.isEmpty else { return }
        tableView.deselectAll(nil)
        preferences.audioNotSuggestedBundleIDs.subtract(removed)
    }

    @objc private func removeAll() {
        preferences.audioNotSuggestedBundleIDs = []
    }

    func numberOfRows(in tableView: NSTableView) -> Int { bundleIDs.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let bundleID = bundleIDs[row]
        let icon = AppCatalog.shared.icon(for: bundleID).copy() as! NSImage
        icon.size = NSSize(width: 16, height: 16)
        let name = NSTextField(labelWithString: AppCatalog.shared.name(for: bundleID))
        name.lineBreakMode = .byTruncatingTail
        let view = NSStackView(views: [NSImageView(image: icon), name])
        view.spacing = 6
        view.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
    }

    /// A table whose Delete key removes the selected rows.
    final class Table: NSTableView {
        var onDelete: (() -> Void)?

        override func keyDown(with event: NSEvent) {
            guard let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value,
                  key == UInt32(NSDeleteCharacter) || key == UInt32(NSDeleteFunctionKey) else { return super.keyDown(with: event) }
            onDelete?()
        }
    }
}
