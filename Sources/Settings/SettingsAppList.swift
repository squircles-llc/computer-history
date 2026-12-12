import AppKit

/// A list of apps the user chose, in a group of a pane, as System Settings shows such a
/// list: only the chosen apps, in a table without a scroll view of its own, as tall as its
/// rows, and under it the buttons "+" and "−". "+" opens a sheet that lists every other app
/// (`SettingsAddAppsViewController`); "−", the Delete key, alone or with Command, and the
/// Edit menu's Delete take the selected apps off the list. Nothing asks: Undo (⌘Z) puts
/// back what was taken off, and takes off again what was added. While the list
/// cannot be changed it is dimmed, selects nothing and keeps its apps. While it has no
/// apps it is one line that says so, over the buttons.
final class SettingsAppList: NSObject {
    /// The table, the line that says that the list is empty, and the buttons.
    let view = NSStackView()
    let table: SettingsAppTable
    var tableView: NSTableView { table.tableView }
    let addButton: NSButton
    let removeButton: NSButton
    let placeholder: SettingsListPlaceholder
    /// "Add": what "+" is named, and the button of the sheet it opens.
    static let addTitle = LocalizedStringResource("Add", comment: "In Settings, a list of apps: the VoiceOver label and tooltip of the button “+” under the list, which opens a sheet that adds apps to it, and the button of that sheet that adds the selected apps.")
    /// The height of the line of buttons under the list.
    static let barHeight: CGFloat = 28
    private let bar = NSView()
    let list: SettingsPage.AppList
    private let height: NSLayoutConstraint
    /// The sheet that adds apps, while it is open.
    private(set) var sheet: SettingsAddAppsViewController?
    /// Shows the sheet on the list's window; a test gives another way, as it shows nothing.
    var present: (SettingsAppList, SettingsAddAppsViewController) -> Void = { list, sheet in
        list.view.window?.contentViewController?.presentAsSheet(sheet)
    }

    init(list: SettingsPage.AppList, title: String?) {
        self.list = list
        table = SettingsAppTable(icons: list.icons, rowHeight: SettingsRowView.minimumHeight, showsSeparators: true, label: title)
        addButton = Self.makeButton(symbol: "plus", label: list.strings(Self.addTitle))
        removeButton = Self.makeButton(symbol: "minus", label: list.strings(.init("Remove", comment: "In Settings, the VoiceOver label and tooltip of the button “−” under a list of apps, which removes the selected apps from the list.")))
        placeholder = SettingsListPlaceholder(text: list.empty)
        height = table.tableView.heightAnchor.constraint(equalToConstant: 0)
        super.init()
        table.onSelectionChange = { [weak self] in self?.updateButtons() }
        table.onDelete = { [weak self] in self?.removeSelected() }
        height.isActive = true
        // Whoever presses the buttons by name finds them by the list's identifier.
        addButton.setAccessibilityIdentifier(list.rowPrefix + "add")
        removeButton.setAccessibilityIdentifier(list.rowPrefix + "remove")
        addButton.target = self
        addButton.action = #selector(addPressed)
        removeButton.target = self
        removeButton.action = #selector(removeSelected)
        let separator = SettingsGroupView.makeSeparator()
        for view in [separator, addButton, removeButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(view)
        }
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 0
        for arranged in [tableView, placeholder, bar] { view.addArrangedSubview(arranged) }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: bar.topAnchor),
            separator.leadingAnchor.constraint(equalTo: bar.leadingAnchor), separator.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            addButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: SettingsRowView.inset - 4),
            addButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            removeButton.leadingAnchor.constraint(equalTo: addButton.trailingAnchor),
            removeButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            bar.widthAnchor.constraint(equalTo: view.widthAnchor), tableView.widthAnchor.constraint(equalTo: view.widthAnchor),
            placeholder.widthAnchor.constraint(equalTo: view.widthAnchor),
        ])
        refresh()
    }

    /// A button of the line under the list: a symbol without a bezel, as under a list of
    /// System Settings.
    private static func makeButton(symbol: String, label: String) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(), target: nil, action: nil)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = label
        button.setAccessibilityLabel(label)
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 24), button.heightAnchor.constraint(equalToConstant: 24)])
        return button
    }

    /// The chosen apps, by name.
    private func chosen() -> [AppCatalog.Application] {
        list.chosen().map { AppCatalog.Application(bundleID: $0, name: list.icons.name(for: $0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Reads the apps and whether the list can be changed again. A row that stays keeps
    /// its selection.
    func refresh() {
        table.applications = chosen()
        let count = table.applications.count
        height.constant = table.contentHeight
        tableView.isHidden = count == 0
        placeholder.isHidden = count > 0
        let isEnabled = list.isEnabled()
        if !isEnabled { tableView.deselectAll(nil) }
        tableView.isEnabled = isEnabled
        tableView.alphaValue = isEnabled ? 1 : 0.5
        placeholder.isDimmed = !isEnabled
        updateButtons()
    }

    private func updateButtons() {
        let isEnabled = list.isEnabled()
        addButton.isEnabled = isEnabled
        removeButton.isEnabled = isEnabled && !tableView.selectedRowIndexes.isEmpty
    }

    /// The row of an app, by the identifier of its row in Settings.
    func row(withID id: String) -> Int? {
        id.hasPrefix(list.rowPrefix) ? table.row(of: String(id.dropFirst(list.rowPrefix.count))) : nil
    }

    @objc private func removeSelected() {
        guard list.isEnabled() else { return }
        let removed = table.selection
        guard !removed.isEmpty else { return }
        remove(removed)
    }

    /// Takes apps off the list, and lets the window's Undo put them back.
    private func remove(_ apps: [String]) {
        list.remove(apps)
        refresh()
        registerUndo(name: list.strings(.init("undo.removeApps", defaultValue: "Remove Apps", comment: "In Settings, a list of apps: the name of the change that took apps off the list, in the Edit menu’s Undo and Redo, such as Undo Remove Apps."))) { $0.put(apps) }
    }

    /// Puts apps on the list, selected, and lets the window's Undo take them off again.
    private func put(_ apps: [String]) {
        list.add(apps)
        refresh()
        // What was added is what is selected, so that it is seen and can be taken off again.
        tableView.selectRowIndexes(IndexSet(apps.compactMap { table.row(of: $0) }), byExtendingSelection: false)
        registerUndo(name: list.strings(.init("undo.addApps", defaultValue: "Add Apps", comment: "In Settings, a list of apps: the name of the change that put apps on the list, in the Edit menu’s Undo and Redo, such as Undo Add Apps."))) { $0.remove(apps) }
    }

    private func registerUndo(name: String, _ undo: @escaping (SettingsAppList) -> Void) {
        guard let undoManager = tableView.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { list in MainActor.assumeIsolated { undo(list) } }
        undoManager.setActionName(name)
    }

    @objc private func addPressed() { add(selecting: nil) }

    /// Opens the sheet that adds apps, on the list's window, with an app selected when one is named.
    /// Nothing opens while the list is not in a window, as the sheet would have nowhere to show.
    func add(selecting bundleID: String?) {
        guard list.isEnabled(), sheet == nil, view.window != nil else { return }
        let sheet = SettingsAddAppsViewController(list: list, selecting: bundleID) { [weak self] chosen in
            guard let self else { return }
            self.sheet = nil
            // Other… can name an app that is on the list already, in any letter case, or this
            // app; only the other apps not on it are added, selected, taken off by Undo and
            // offered for deletion.
            var known = Set(list.chosen().map { $0.lowercased() })
            if let own = Bundle.main.bundleIdentifier { known.insert(own.lowercased()) }
            var added: [String] = []
            for app in chosen where known.insert(app.lowercased()).inserted { added.append(app) }
            guard !added.isEmpty else { return }
            put(added)
            if let window = view.window { list.didAdd?(window, added) }
        }
        self.sheet = sheet
        present(self, sheet)
    }
}
