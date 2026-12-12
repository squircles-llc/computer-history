import AppKit

/// A list in a group whose items the user takes off it: a table without a scroll view of
/// its own, as tall as its rows, and under it the buttons "Remove", for the selected rows,
/// and "Remove All". Rows are selected as in any list of the system, several with Shift
/// and Command. The Delete key, alone or with Command, and the Edit menu's Delete remove
/// the selected rows too. Nothing asks. While the list cannot be changed it is dimmed,
/// selects nothing and keeps its items.
final class SettingsRemovableList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("removableItem")
    /// The table, the line that says that the list is empty, and the buttons.
    let view = NSStackView()
    let tableView: NSTableView = RemovableListTableView()
    let removeButton: NSButton
    let removeAllButton: NSButton
    let emptyLabel: NSTextField
    /// The items shown, in the list's order.
    private(set) var items: [SettingsPage.RemovableList.Item] = []
    private let list: SettingsPage.RemovableList
    private let height: NSLayoutConstraint

    init(list: SettingsPage.RemovableList, title: String?) {
        self.list = list
        removeButton = NSButton(title: list.strings(.init("Remove", comment: "In Settings, a button under a list that removes the selected items from it.")), target: nil, action: nil)
        removeAllButton = NSButton(title: list.strings(.init("Remove All", comment: "In Settings, a button under a list that removes every item from it.")), target: nil, action: nil)
        emptyLabel = NSTextField(labelWithString: list.empty)
        height = tableView.heightAnchor.constraint(equalToConstant: SettingsRowView.minimumHeight)
        super.init()
        let column = NSTableColumn(identifier: Self.cellIdentifier)
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = SettingsRowView.minimumHeight
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(title)
        (tableView as? RemovableListTableView)?.onDelete = { [weak self] in self?.removeSelected() }
        height.isActive = true

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        removeButton.target = self
        removeButton.action = #selector(removeSelected)
        removeAllButton.target = self
        removeAllButton.action = #selector(removeAll)
        let bar = NSView()
        let separator = SettingsGroupView.makeSeparator()
        for view in [separator, removeButton, removeAllButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(view)
        }
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 0
        for arranged in [tableView, emptyLabel, bar] { view.addArrangedSubview(arranged) }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: bar.topAnchor),
            separator.leadingAnchor.constraint(equalTo: bar.leadingAnchor), separator.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            removeAllButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -SettingsRowView.inset),
            removeAllButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            removeButton.trailingAnchor.constraint(equalTo: removeAllButton.leadingAnchor, constant: -8),
            removeButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            bar.heightAnchor.constraint(equalToConstant: SettingsRowView.minimumHeight),
            bar.widthAnchor.constraint(equalTo: view.widthAnchor), tableView.widthAnchor.constraint(equalTo: view.widthAnchor),
            emptyLabel.widthAnchor.constraint(equalTo: view.widthAnchor), emptyLabel.heightAnchor.constraint(equalToConstant: SettingsRowView.minimumHeight),
        ])
        refresh()
    }

    /// Reads the items and whether the list can be changed again. A row that stays keeps
    /// its selection.
    func refresh() {
        let current = list.items()
        if current.map(\.id) != items.map(\.id) || current.map(\.title) != items.map(\.title) {
            let selected = Set(tableView.selectedRowIndexes.map { items[$0].id })
            items = current
            tableView.reloadData()
            tableView.selectRowIndexes(IndexSet(items.indices.filter { selected.contains(items[$0].id) }), byExtendingSelection: false)
            height.constant = CGFloat(items.count) * SettingsRowView.minimumHeight
        }
        tableView.isHidden = items.isEmpty
        emptyLabel.isHidden = !items.isEmpty
        let isEnabled = list.isEnabled()
        if !isEnabled { tableView.deselectAll(nil) }
        tableView.isEnabled = isEnabled
        tableView.alphaValue = isEnabled ? 1 : 0.5
        emptyLabel.textColor = isEnabled ? .secondaryLabelColor : .tertiaryLabelColor
        updateButtons()
    }

    private func updateButtons() {
        let isEnabled = list.isEnabled()
        removeButton.isEnabled = isEnabled && !tableView.selectedRowIndexes.isEmpty
        removeAllButton.isEnabled = isEnabled && !items.isEmpty
    }

    /// The row of an item, by the identifier of its row in Settings.
    func row(withID id: String) -> Int? { items.firstIndex { $0.id == id } }

    @objc private func removeSelected() {
        guard list.isEnabled() else { return }
        let removed = tableView.selectedRowIndexes.map { items[$0].id }
        guard !removed.isEmpty else { return }
        list.remove(removed)
        refresh()
    }

    @objc private func removeAll() {
        guard list.isEnabled() else { return }
        list.remove(items.map(\.id))
        refresh()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? SettingsListCellView
            ?? SettingsListCellView(identifier: Self.cellIdentifier, iconPoints: ExcludedApplicationsList.iconPoints)
        let item = items[row]
        cell.show(name: item.title)
        cell.icon = item.icon?()
        cell.showsSeparator = row < items.count - 1
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }
}

/// The list's table, whose Delete key and Delete command remove the selected rows.
private final class RemovableListTableView: NSTableView {
    var onDelete: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        // Delete and Forward Delete, alone or with Command as in Finder.
        let deletes = [NSDeleteCharacter, NSBackspaceCharacter, NSDeleteFunctionKey]
        guard let key = event.charactersIgnoringModifiers?.unicodeScalars.first.map({ Int($0.value) }), deletes.contains(key),
              event.modifierFlags.isDisjoint(with: [.option, .control, .shift]) else { return super.keyDown(with: event) }
        onDelete()
    }

    @objc func delete(_ sender: Any?) { onDelete() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(delete(_:)) ? isEnabled && !selectedRowIndexes.isEmpty : super.validateUserInterfaceItem(item)
    }
}
