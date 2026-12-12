import AppKit

/// The list of apps to exclude from recordings, in a group of the Screen pane: a table
/// without a scroll view of its own, as tall as its rows, which makes only the rows that
/// are in sight as the pane scrolls.
///
/// A list longer than the pane shows at once has a search field over it that keeps the
/// rows its words match, by the same matching as the window's search. The apps that are
/// excluded come first, as they were when the pane was last shown; a switch that is turned
/// does not move its row.
final class ExcludedApplicationsList: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    /// The most rows a list has without a search field: what the pane shows at the
    /// window's first height.
    static let mostRowsWithoutSearch = 15

    /// The side of an app's icon in the list, in points.
    static let iconPoints: CGFloat = 20

    /// The search field, the table, and the line that says that nothing was found.
    let view = NSStackView()
    let tableView = NSTableView()
    let searchField = NSSearchField()
    private let list: SettingsPage.ApplicationList
    private let page: SettingsPage.ID
    /// The apps as they were read, by name.
    private var read: [SettingsPage.Application] = []
    /// Every app of the list, in the list's order.
    private(set) var all: [SettingsPage.Application] = []
    /// The apps shown: all, or those the field's words match.
    private(set) var applications: [SettingsPage.Application] = []
    /// The parts of each shown app's name that the field's words matched, by bundle identifier.
    private var matches: [String: [Range<String.Index>]] = [:]
    private var index: SettingsSearchIndex
    private let searchBar = NSView()
    private let noResults: NSTextField
    private let height: NSLayoutConstraint

    init(list: SettingsPage.ApplicationList, page: SettingsPage.ID) {
        self.list = list
        self.page = page
        index = SettingsSearchIndex(entries: [], locale: list.strings.locale)
        noResults = NSTextField(labelWithString: list.strings("No Results"))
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

        searchField.placeholderString = list.strings("Search")
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.setAccessibilityLabel(list.strings("Search Apps"))
        let separator = SettingsGroupView.makeSeparator()
        for view in [searchField, separator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            searchBar.addSubview(view)
        }
        let inset = SettingsRowView.inset
        noResults.textColor = .secondaryLabelColor
        noResults.alignment = .center
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 0
        for arranged in [searchBar, tableView, noResults] { view.addArrangedSubview(arranged) }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: searchBar.topAnchor, constant: 8), searchField.bottomAnchor.constraint(equalTo: searchBar.bottomAnchor, constant: -8),
            searchField.leadingAnchor.constraint(equalTo: searchBar.leadingAnchor, constant: inset),
            searchField.trailingAnchor.constraint(equalTo: searchBar.trailingAnchor, constant: -inset),
            separator.leadingAnchor.constraint(equalTo: searchBar.leadingAnchor), separator.trailingAnchor.constraint(equalTo: searchBar.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: searchBar.bottomAnchor),
            searchBar.widthAnchor.constraint(equalTo: view.widthAnchor), tableView.widthAnchor.constraint(equalTo: view.widthAnchor),
            noResults.widthAnchor.constraint(equalTo: view.widthAnchor), noResults.heightAnchor.constraint(equalToConstant: SettingsRowView.minimumHeight),
        ])
        searchBar.isHidden = true
        noResults.isHidden = true
    }

    /// Reads the apps and lists them, the excluded ones first.
    func load() async {
        let loaded = await list.load()
        let ordered = loaded.filter { list.isExcluded($0.bundleID) } + loaded.filter { !list.isExcluded($0.bundleID) }
        guard loaded != read || ordered != all else { return }
        read = loaded
        all = ordered
        index = SettingsSearchIndex(entries: ordered.map {
            .init(destination: SettingsDestination(page, row: SettingsPage.applicationRowID($0.bundleID)), title: $0.name, keywords: [$0.bundleID], page: "")
        }, locale: list.strings.locale)
        searchBar.isHidden = ordered.count <= Self.mostRowsWithoutSearch
        if searchBar.isHidden { searchField.stringValue = "" }
        filter()
    }

    func controlTextDidChange(_ notification: Notification) { filter() }

    /// Shows the apps that the field's words match, in the list's order; all of them while
    /// the field is empty.
    private func filter() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            applications = all
            matches = [:]
        } else {
            matches = Dictionary(uniqueKeysWithValues: index.results(for: query, limit: .max).compactMap { result in
                result.destination.row.map { ($0, result.matches) }
            })
            applications = all.filter { matches[SettingsPage.applicationRowID($0.bundleID)] != nil }
        }
        noResults.isHidden = !applications.isEmpty || query.isEmpty
        tableView.isHidden = applications.isEmpty && !query.isEmpty
        height.constant = CGFloat(max(applications.count, 1)) * SettingsRowView.minimumHeight
        tableView.reloadData()
    }

    /// Sets the switches in sight to what is excluded now.
    func refresh() {
        tableView.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? ExcludedApplicationCellView, applications.indices.contains(row) else { return }
            cell.toggle.state = list.isExcluded(applications[row].bundleID) ? .on : .off
        }
    }

    /// The row of an app, by the identifier of its row in Settings. An app that the
    /// field's words keep out of the list is shown again: the field is emptied.
    func row(withID id: String) -> Int? {
        func find() -> Int? { applications.firstIndex { SettingsPage.applicationRowID($0.bundleID) == id } }
        if let row = find() { return row }
        guard !searchField.stringValue.isEmpty else { return nil }
        searchField.stringValue = ""
        filter()
        return find()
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
        cell.show(name: application.name, matches: matches[SettingsPage.applicationRowID(application.bundleID)] ?? [])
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
