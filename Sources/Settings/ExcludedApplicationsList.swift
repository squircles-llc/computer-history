import AppKit

/// The list of apps to exclude from recordings, in a group of the Screen pane: a table
/// without a scroll view of its own, as tall as its rows, which makes only the rows that
/// are in sight as the pane scrolls.
///
/// No row waits for its icon: each is drawn once away from the main thread at the size, the
/// scale and the appearance shown (`AppCatalog.drawIcons`), the rows in sight first and every
/// other row after them, so a scroll finds them drawn.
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
    let tableView: NSTableView = ExcludedApplicationsTableView()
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
    /// The row of each shown app, by bundle identifier.
    private var rows: [String: Int] = [:]
    /// The style the rows' icons were last given in.
    private var shownStyle: AppCatalog.IconStyle?
    private var drawnObservation: (any NSObjectProtocol)?
    private var index: SettingsSearchIndex
    private let searchBar = NSView()
    private let noResults: NSTextField
    private let height: NSLayoutConstraint

    init(list: SettingsPage.ApplicationList, page: SettingsPage.ID) {
        self.list = list
        self.page = page
        index = SettingsSearchIndex(entries: [], locale: list.strings.locale)
        noResults = NSTextField(labelWithString: list.strings(.init("No Results", comment: "In Settings, Screen: what the list of apps to exclude shows when its search finds nothing.")))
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

        searchField.placeholderString = list.strings(.search)
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.setAccessibilityLabel(list.strings(.init("Search Apps", comment: "In Settings, Screen: the VoiceOver label of the search field above the list of apps to exclude.")))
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

        // An icon is drawn for the display and the appearance it is shown in.
        (tableView as? ExcludedApplicationsTableView)?.styleMayHaveChanged = { [weak self] in self?.styleMayHaveChanged() }
        drawnObservation = NotificationCenter.default.addObserver(forName: AppCatalog.didDrawIconNotification, object: list.icons, queue: nil) { [weak self] notification in
            guard let bundleID = notification.userInfo?[AppCatalog.bundleIDKey] as? String,
                  let style = notification.userInfo?[AppCatalog.styleKey] as? AppCatalog.IconStyle else { return }
            MainActor.assumeIsolated { self?.iconDrawn(for: bundleID, style: style) }
        }
    }

    isolated deinit {
        if let drawnObservation { NotificationCenter.default.removeObserver(drawnObservation) }
    }

    /// The style icons are drawn in where the list is shown now; `nil` while it is in no window.
    private var iconStyle: AppCatalog.IconStyle? {
        tableView.window == nil ? nil : AppCatalog.IconStyle(points: Self.iconPoints, in: tableView)
    }

    /// When the window, its display or the appearance changed the style icons are drawn in,
    /// the rows take icons of the new style.
    private func styleMayHaveChanged() {
        guard let style = iconStyle, style != shownStyle else { return }
        shownStyle = style
        tableView.reloadData()
        drawIconsAhead()
    }

    /// Has every listed app's icon drawn, in the order of the list, after those of the rows
    /// in sight, which ask for theirs first.
    private func drawIconsAhead() {
        guard let iconStyle else { return }
        list.icons.drawIcons(for: all.map(\.bundleID), style: iconStyle)
    }

    private func iconDrawn(for bundleID: String, style: AppCatalog.IconStyle) {
        guard style == iconStyle, let row = rows[bundleID],
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ExcludedApplicationCellView else { return }
        cell.icon = list.icons.drawnIcon(for: bundleID, style: style)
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
        drawIconsAhead()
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
        rows = Dictionary(applications.enumerated().map { ($1.bundleID, $0) }) { first, _ in first }
        noResults.isHidden = !applications.isEmpty || query.isEmpty
        tableView.isHidden = applications.isEmpty && !query.isEmpty
        height.constant = CGFloat(max(applications.count, 1)) * SettingsRowView.minimumHeight
        tableView.reloadData()
    }

    /// Sets the switches in sight to what is excluded now.
    func refresh() {
        tableView.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? ExcludedApplicationCellView, applications.indices.contains(row) else { return }
            cell.isExcluded = list.isExcluded(applications[row].bundleID)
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
            cell.onChange = { [weak self, weak cell] isExcluded in
                guard let self, let cell else { return }
                let row = self.tableView.row(for: cell)
                guard self.applications.indices.contains(row) else { return }
                self.list.setExcluded(self.applications[row].bundleID, isExcluded)
            }
            return cell
        }()
        cell.show(name: application.name, matches: matches[SettingsPage.applicationRowID(application.bundleID)] ?? [])
        cell.isExcluded = list.isExcluded(application.bundleID)
        cell.exclusionControl.setAccessibilityIdentifier(SettingsPage.applicationRowID(application.bundleID))
        let style = iconStyle
        shownStyle = style
        cell.icon = style.flatMap { list.icons.drawnIcon(for: application.bundleID, style: $0) }
        if cell.icon == nil, let style { list.icons.drawIcons(for: [application.bundleID], style: style, first: true) }
        cell.showsSeparator = row < applications.count - 1
        return cell
    }

}

/// The list's table, which says when the window, the display or the appearance it is shown
/// in may have changed.
private final class ExcludedApplicationsTableView: NSTableView {
    var styleMayHaveChanged: () -> Void = {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        styleMayHaveChanged()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        styleMayHaveChanged()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        styleMayHaveChanged()
    }
}
