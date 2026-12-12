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
    private let strings: SettingsStrings
    /// What the words in the field found; `nil` while the field is empty.
    private(set) var results: [SettingsSearchIndex.Result]?
    let tableView = NSTableView()
    /// The words that found nothing, which the list then says in its one row.
    private var unmatched: String?
    /// Whether the selection is being set by the app, not chosen by the user.
    private var isSelecting = false

    private static let pageCell = NSUserInterfaceItemIdentifier("page")
    private static let resultCell = NSUserInterfaceItemIdentifier("result")
    private static let noResultsCell = NSUserInterfaceItemIdentifier("noResults")

    init(pages: [SettingsPage], strings: SettingsStrings, index: SettingsSearchIndex, currentPage: SettingsPage.ID) {
        self.pages = pages
        self.strings = strings
        self.index = index
        self.currentPage = currentPage
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The search field as the sidebar's top accessory, at the size of a toolbar's controls.
    /// The list scrolls under it and fades there, by the system's soft edge effect.
    func makeSearchAccessory() -> NSSplitViewItemAccessoryViewController {
        searchField.controlSize = .large
        searchField.placeholderString = strings(.search)
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        // The field is the accessory's view: the system gives an accessory the sidebar's
        // content insets, which are those of the list's selection, and the space over and under it.
        let accessory = NSSplitViewItemAccessoryViewController()
        accessory.view = searchField
        accessory.preferredScrollEdgeEffectStyle = .soft
        return accessory
    }

    override func loadView() {
        tableView.addTableColumn(NSTableColumn(identifier: Self.pageCell))
        tableView.headerView = nil
        tableView.style = .sourceList
        tableView.usesAutomaticRowHeights = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.setAccessibilityLabel(strings(.init("Settings", comment: "The VoiceOver label of the list of panes in the sidebar of the Settings window.")))
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        view = scrollView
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
        unmatched = results?.isEmpty == true ? query : nil
        tableView.reloadData()
        select(results == nil ? pages.firstIndex { $0.id == currentPage } : results?.isEmpty == false ? 0 : nil)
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

    func numberOfRows(in tableView: NSTableView) -> Int { unmatched == nil ? results?.count ?? pages.count : 1 }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { unmatched == nil }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if let unmatched { return noResultsCell(for: unmatched) }
        guard let results else {
            let cell = tableView.makeView(withIdentifier: Self.pageCell, owner: self) as? SettingsSidebarCellView ?? SettingsSidebarCellView(identifier: Self.pageCell)
            cell.show(title: NSAttributedString(string: pages[row].title), place: [], locale: strings.locale, symbolName: pages[row].symbolName)
            return cell
        }
        let result = results[row]
        let cell = tableView.makeView(withIdentifier: Self.resultCell, owner: self) as? SettingsSidebarCellView ?? SettingsSidebarCellView(identifier: Self.resultCell)
        // The characters that matched are set heavier, as the system does where it completes what is typed.
        let title = NSMutableAttributedString(string: result.title)
        let font = cell.textField?.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        for range in result.matches {
            title.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask), range: NSRange(range, in: result.title))
        }
        cell.show(title: title, place: result.place, locale: strings.locale, symbolName: pages.first { $0.id == result.destination.page }?.symbolName ?? "gearshape")
        return cell
    }

    /// The row that says the words found nothing, in the system's words for it.
    private func noResultsCell(for query: String) -> NSView {
        let title = NSTextField(wrappingLabelWithString: strings(.init("No Results for “\(query)”", comment: "In the sidebar of the Settings window, when a search finds nothing. The placeholder is the words searched for; use the quotation marks of your language.")))
        title.font = .preferredFont(forTextStyle: .headline)
        let hint = NSTextField(wrappingLabelWithString: strings(.init("Check the spelling or try a new search.", comment: "In the sidebar of the Settings window, under the title that says a search found nothing.")))
        hint.font = .preferredFont(forTextStyle: .subheadline)
        hint.textColor = .secondaryLabelColor
        for label in [title, hint] {
            label.alignment = .center
            label.isSelectable = false
        }
        let stack = NSStackView(views: [title, hint])
        stack.orientation = .vertical
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 6, bottom: 8, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.identifier = Self.noResultsCell
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: cell.topAnchor), stack.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor), stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
        ])
        return cell
    }
}
