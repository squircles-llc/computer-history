import AppKit

/// The list of apps to exclude from recordings, in a group of the Screen pane: a table
/// without a scroll view of its own, as tall as its rows, which makes only the rows that
/// are in sight as the pane scrolls.
final class ExcludedApplicationsList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    /// The side of an app's icon in the list, in points.
    static let iconPoints: CGFloat = 20

    let tableView = NSTableView()
    private let list: SettingsPage.ApplicationList
    private(set) var applications: [SettingsPage.Application] = []
    private let height: NSLayoutConstraint

    init(list: SettingsPage.ApplicationList) {
        self.list = list
        height = tableView.heightAnchor.constraint(equalToConstant: SettingsRowView.minimumHeight)
        super.init()
        let column = NSTableColumn(identifier: ExcludedApplicationCellView.identifier)
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = SettingsRowView.minimumHeight
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        // The keyboard goes to the rows' switches, not to the table.
        tableView.refusesFirstResponder = true
        tableView.dataSource = self
        tableView.delegate = self
        height.isActive = true
    }

    /// Reads the apps and lists them.
    func load() async {
        let loaded = await list.load()
        guard loaded != applications else { return }
        applications = loaded
        height.constant = CGFloat(max(loaded.count, 1)) * SettingsRowView.minimumHeight
        tableView.reloadData()
    }

    /// Sets the switches in sight to what is excluded now.
    func refresh() {
        tableView.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? ExcludedApplicationCellView, applications.indices.contains(row) else { return }
            cell.toggle.state = list.isExcluded(applications[row].bundleID) ? .on : .off
        }
    }

    /// The row of an app, by the identifier of its row in Settings.
    func row(withID id: String) -> Int? {
        applications.firstIndex { SettingsPage.applicationRowID($0.bundleID) == id }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { applications.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let application = applications[row]
        let cell = tableView.makeView(withIdentifier: ExcludedApplicationCellView.identifier, owner: self) as? ExcludedApplicationCellView ?? {
            let cell = ExcludedApplicationCellView(iconPoints: Self.iconPoints)
            cell.toggle.target = self
            cell.toggle.action = #selector(exclusionDidChange(_:))
            return cell
        }()
        cell.name = application.name
        cell.toggle.state = list.isExcluded(application.bundleID) ? .on : .off
        cell.toggle.setAccessibilityIdentifier(SettingsPage.applicationRowID(application.bundleID))
        cell.icon = AppCatalog.shared.icon(for: application.bundleID)
        cell.showsSeparator = row < applications.count - 1
        return cell
    }

    @objc private func exclusionDidChange(_ sender: NSSwitch) {
        let row = tableView.row(for: sender)
        guard applications.indices.contains(row) else { return }
        list.setExcluded(applications[row].bundleID, sender.state == .on)
    }
}
