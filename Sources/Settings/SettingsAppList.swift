import AppKit

/// A list of apps the user chose, in a group of a pane, as System Settings shows such a
/// list: only the chosen apps, in a table without a scroll view of its own, as tall as its
/// rows, and under it the buttons "+" and "−". "+" opens a sheet that lists every other app
/// (`SettingsAddAppsViewController`); "−", the Delete key, alone or with Command, and the
/// Edit menu's Delete take the selected apps off the list. Nothing asks. While the list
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
    private let list: SettingsPage.AppList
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
        addButton.action = #selector(add)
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
        height.constant = CGFloat(count) * SettingsRowView.minimumHeight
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
        list.remove(removed)
        refresh()
    }

    /// Opens the sheet that adds apps, on the list's window.
    @objc private func add() {
        guard list.isEnabled(), sheet == nil else { return }
        let sheet = SettingsAddAppsViewController(list: list) { [weak self] added in
            guard let self else { return }
            self.sheet = nil
            guard !added.isEmpty else { return }
            list.add(added)
            refresh()
            // What was added is what is selected, so that it is seen and can be taken off again.
            tableView.selectRowIndexes(IndexSet(added.compactMap { self.table.row(of: $0) }), byExtendingSelection: false)
        }
        self.sheet = sheet
        present(self, sheet)
    }
}
