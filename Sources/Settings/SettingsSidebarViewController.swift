import AppKit

/// The sidebar of Settings: the search field, and under it the list of panes, or, while
/// the field holds words, the settings they find.
final class SettingsSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let searchField = NSSearchField()
    /// Called with the place the user chose: a pane, or a result of the search.
    var onOpen: (SettingsDestination, _ title: String) -> Void = { _, _ in }
    /// Everything search can find. Replaced when the rows that come from data are read.
    var index: SettingsSearchIndex {
        didSet { if results != nil { search() } }
    }
    /// The pane shown in the window, selected in the list of panes.
    var currentPage: SettingsPage.ID {
        didSet { if results == nil { select(pages.firstIndex { $0.id == currentPage }) } }
    }

    private let pages: [SettingsPage]
    /// What the words in the field found; `nil` while the field is empty.
    private(set) var results: [SettingsSearchIndex.Result]?
    private let tableView = NSTableView()
    /// Says that the words found nothing; made when they first do.
    private var noResults: (view: NSStackView, title: NSTextField)?
    /// Whether the selection is being set by the app, not chosen by the user.
    private var isSelecting = false

    private static let pageCell = NSUserInterfaceItemIdentifier("page")
    private static let resultCell = NSUserInterfaceItemIdentifier("result")

    init(pages: [SettingsPage], index: SettingsSearchIndex, currentPage: SettingsPage.ID) {
        self.pages = pages
        self.index = index
        self.currentPage = currentPage
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The search field as the bar at the top of the sidebar, over which the list scrolls.
    func makeSearchAccessory() -> NSSplitViewItemAccessoryViewController {
        searchField.controlSize = .large
        searchField.placeholderString = "Search"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.translatesAutoresizingMaskIntoConstraints = false
        let bar = NSView()
        bar.addSubview(searchField)
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: bar.topAnchor, constant: 2), searchField.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            searchField.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10), searchField.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
        ])
        let accessory = NSSplitViewItemAccessoryViewController()
        accessory.view = bar
        return accessory
    }

    override func loadView() {
        tableView.addTableColumn(NSTableColumn(identifier: Self.pageCell))
        tableView.headerView = nil
        tableView.style = .sourceList
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.setAccessibilityLabel("Settings")
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false

        let container = NSView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor), scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor), scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        view = container
        tableView.reloadData()
        select(pages.firstIndex { $0.id == currentPage })
    }

    /// Puts the insertion point in the search field.
    func focusSearch() {
        view.window?.makeFirstResponder(searchField)
    }

    // MARK: - Search

    func controlTextDidChange(_ notification: Notification) { search() }

    /// Lists what the field's words find, the first result selected; the panes when the
    /// field is empty.
    private func search() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        results = query.isEmpty ? nil : index.results(for: query)
        tableView.reloadData()
        if results?.isEmpty == true {
            let noResults = noResults ?? makeNoResults()
            noResults.title.stringValue = "No Results for “\(query)”"
            noResults.view.isHidden = false
        } else {
            noResults?.view.isHidden = true
        }
        select(results == nil ? pages.firstIndex { $0.id == currentPage } : results?.isEmpty == false ? 0 : nil)
    }

    private func makeNoResults() -> (view: NSStackView, title: NSTextField) {
        let title = NSTextField(wrappingLabelWithString: "")
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let hint = NSTextField(wrappingLabelWithString: "Check the spelling or try a new search.")
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [title, hint])
        for label in [title, hint] {
            label.alignment = .center
            label.isSelectable = false
        }
        stack.orientation = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 28),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
        ])
        noResults = (stack, title)
        return (stack, title)
    }

    /// The arrow keys and Return work the list from the field.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = tableView.selectedRow + step
            guard row >= 0, row < tableView.numberOfRows else { return true }
            select(row)
            if results == nil { openSelection() }
            return true
        case #selector(NSResponder.insertNewline(_:)):
            openSelection()
            return true
        default:
            return false
        }
    }

    // MARK: - The list

    private func select(_ row: Int?) {
        isSelecting = true
        defer { isSelecting = false }
        guard let row else { return tableView.deselectAll(nil) }
        tableView.selectRowIndexes([row], byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }

    private func openSelection() {
        let row = tableView.selectedRow
        if let results {
            guard results.indices.contains(row) else { return }
            onOpen(results[row].destination, results[row].title)
        } else if pages.indices.contains(row), pages[row].id != currentPage {
            onOpen(SettingsDestination(pages[row].id), pages[row].title)
        }
    }

    @objc private func rowClicked() { openSelection() }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // A click is the table's action; here the arrow keys moved the selection in the list.
        guard !isSelecting, results == nil || NSApp.currentEvent?.type == .keyDown else { return }
        openSelection()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results?.count ?? pages.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard let results, results[row].context != nil else { return 32 }
        return 44
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let results else {
            let cell = tableView.makeView(withIdentifier: Self.pageCell, owner: self) as? SettingsSidebarCellView ?? SettingsSidebarCellView(identifier: Self.pageCell, isResult: false)
            cell.show(title: NSAttributedString(string: pages[row].title), context: nil, symbolName: pages[row].symbolName)
            return cell
        }
        let result = results[row]
        let cell = tableView.makeView(withIdentifier: Self.resultCell, owner: self) as? SettingsSidebarCellView ?? SettingsSidebarCellView(identifier: Self.resultCell, isResult: true)
        // The words that matched are set heavier, as the system does where it completes what is typed.
        let title = NSMutableAttributedString(string: result.title, attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)])
        for range in result.matches {
            title.addAttribute(.font, value: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .bold), range: NSRange(range, in: result.title))
        }
        cell.show(title: title, context: result.context, symbolName: pages.first { $0.id == result.destination.page }?.symbolName ?? "gearshape")
        return cell
    }
}
