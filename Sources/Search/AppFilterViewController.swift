import AppKit

/// The list of recorded apps shown from the search panel's Apps button, each with a
/// checkbox, for choosing which apps to search in.
///
/// It is a popover with a table instead of a menu, because a choice of several things
/// should stay open while they are being ticked, which a menu does not. A list longer than the
/// popover shows has a search field above it, which keeps the rows whose app's name holds the
/// words typed. The arrow keys move a selection through the rows, from the field too, and
/// Space ticks the selected row, the popover staying open.
final class AppFilterViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    /// Called with the chosen bundle identifiers whenever the choice changes. An empty
    /// set means every app.
    var onChange: ((Set<String>) -> Void)?

    private let applications: [(bundleID: String, name: String)]
    private var selection: Set<String>
    private let catalog: AppCatalog
    let tableView = AppFilterTable()
    let scrollView = NSScrollView()
    /// The field that narrows the list, when the list is long; `nil` otherwise.
    private(set) var searchField: NSSearchField?
    /// The apps listed, in the order given: all of them, or those whose name holds the words
    /// in the search field.
    private var shown: [(bundleID: String, name: String)]
    /// The row of each app shown, by bundle identifier.
    private var rows: [String: Int] = [:]
    private var observation: (any NSObjectProtocol)?

    private static let rowHeight: CGFloat = 26
    private static let width: CGFloat = 240
    private static let maximumVisibleRowCount = 14
    /// The search field's distance from the popover's edges.
    private static let fieldInset: CGFloat = 10
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("app")
    fileprivate static let iconPoints: CGFloat = 18

    init(applications: [(bundleID: String, name: String)], selection: Set<String>, catalog: AppCatalog) {
        self.applications = applications
        self.selection = selection
        self.catalog = catalog
        shown = applications
        super.init(nibName: nil, bundle: nil)
        updateRows()
    }

    /// The first row stands for all apps; the apps shown follow.
    private func updateRows() {
        rows = Dictionary(shown.enumerated().map { ($1.bundleID, $0 + 1) }) { first, _ in first }
    }

    isolated deinit {
        if let observation { NotificationCenter.default.removeObserver(observation) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        tableView.addTableColumn(NSTableColumn(identifier: Self.cellIdentifier))
        tableView.headerView = nil
        tableView.style = .inset
        tableView.rowHeight = Self.rowHeight
        tableView.backgroundColor = .clear
        // The selection shows where the arrow keys are; a click ticks a row as well.
        tableView.selectionHighlightStyle = .regular
        tableView.onSpace = { [weak self] in
            guard let self, tableView.selectedRow >= 0 else { return }
            toggle(row: tableView.selectedRow)
        }
        tableView.dataSource = self
        tableView.delegate = self
        // A click anywhere on a row ticks it, not only one on the small checkbox.
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        let isLong = applications.count + 1 > Self.maximumVisibleRowCount
        let container = NSView()
        var fieldHeight: CGFloat = 0
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        if isLong {
            let field = NSSearchField()
            field.controlSize = .regular
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(field)
            NSLayoutConstraint.activate([
                field.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.fieldInset),
                field.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.fieldInset),
                field.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.fieldInset),
                scrollView.topAnchor.constraint(equalTo: field.bottomAnchor, constant: Self.fieldInset / 2),
            ])
            fieldHeight = Self.fieldInset * 1.5 + field.fittingSize.height
            searchField = field
        } else {
            scrollView.topAnchor.constraint(equalTo: container.topAnchor).isActive = true
        }
        view = container
        let visibleRowCount = min(numberOfRows(in: tableView), Self.maximumVisibleRowCount)
        // An inset table pads itself above its first row but not below its last, so
        // the same space is added under the list, as part of what scrolls. The padding
        // is measured from the table instead of assumed.
        tableView.reloadData()
        let padding = tableView.rect(ofRow: 0).minY
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: padding, right: 0)
        preferredContentSize = NSSize(
            width: Self.width, height: fieldHeight + tableView.rect(ofRow: visibleRowCount - 1).maxY + padding
        )
        observation = NotificationCenter.default.addObserver(forName: AppCatalog.didDrawIconNotification, object: catalog, queue: nil) {
            [weak self] notification in
            guard let bundleID = notification.userInfo?[AppCatalog.bundleIDKey] as? String,
                  let style = notification.userInfo?[AppCatalog.styleKey] as? AppCatalog.IconStyle else { return }
            MainActor.assumeIsolated { self?.iconDrawn(for: bundleID, style: style) }
        }
    }

    /// The style icons are drawn in for the popover's appearance and display; `nil` while
    /// it is in no window.
    private var iconStyle: AppCatalog.IconStyle? {
        tableView.window == nil ? nil : AppCatalog.IconStyle(points: Self.iconPoints, in: tableView)
    }

    /// Once the popover is shown (its view is in its window only then), the icons of the rows
    /// on screen are drawn first, then the rest in the order of the list.
    override func viewDidAppear() {
        super.viewDidAppear()
        tableView.reloadData()
        if let iconStyle { catalog.drawIcons(for: applications.map(\.bundleID), style: iconStyle) }
        if let searchField { view.window?.makeFirstResponder(searchField) }
    }

    // MARK: Narrowing the list

    func controlTextDidChange(_ notification: Notification) {
        guard let searchField else { return }
        narrow(to: searchField.stringValue)
    }

    /// Keeps the rows whose app's name holds the words typed, ignoring case and accents, as
    /// Finder's search does.
    func narrow(to text: String) {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        shown = words.isEmpty ? applications : applications.filter { application in words.allSatisfy { application.name.localizedStandardContains($0) } }
        updateRows()
        tableView.reloadData()
    }

    /// Down Arrow in the field moves into the list, at its first app.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            guard tableView.numberOfRows > 0 else { return false }
            view.window?.makeFirstResponder(tableView)
            let row = min(shown.isEmpty ? 0 : 1, tableView.numberOfRows - 1)
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
            return true
        default:
            return false
        }
    }

    private func iconDrawn(for bundleID: String, style: AppCatalog.IconStyle) {
        guard style == iconStyle, let row = rows[bundleID],
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? AppFilterCellView else { return }
        cell.icon = catalog.drawnIcon(for: bundleID, style: style)
    }

    // The first row stands for all apps; the apps follow.
    func numberOfRows(in tableView: NSTableView) -> Int { shown.count + 1 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? AppFilterCellView ?? {
            let cell = AppFilterCellView()
            cell.identifier = Self.cellIdentifier
            cell.checkbox.target = self
            cell.checkbox.action = #selector(checkboxClicked(_:))
            return cell
        }()
        if row == 0 {
            cell.configure(
                title: String(localized: "All Apps", comment: "The first row of the list of apps to keep a search to: no app is chosen."), icon: NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil),
                isOn: selection.isEmpty
            )
        } else {
            let application = shown[row - 1]
            let icon = iconStyle.flatMap { catalog.drawnIcon(for: application.bundleID, style: $0) }
            if icon == nil, let iconStyle { catalog.drawIcons(for: [application.bundleID], style: iconStyle, first: true) }
            cell.configure(title: application.name, icon: icon, isOn: selection.contains(application.bundleID))
        }
        return cell
    }

    @objc private func rowClicked() {
        toggle(row: tableView.clickedRow)
    }

    @objc private func checkboxClicked(_ sender: NSButton) {
        toggle(row: tableView.row(for: sender))
    }

    private func toggle(row: Int) {
        guard row >= 0 else { return }
        if row == 0 {
            selection = []
        } else {
            let bundleID = shown[row - 1].bundleID
            if selection.remove(bundleID) == nil { selection.insert(bundleID) }
        }
        // The selection stays where it was through the new values.
        let selected = tableView.selectedRowIndexes
        tableView.reloadData()
        tableView.selectRowIndexes(selected, byExtendingSelection: false)
        onChange?(selection)
    }
}

/// The app filter's list: Space ticks the selected row, and Escape is Cancel, which closes
/// the popover the list is in. A table view passes an Escape it does not use on as a key
/// press, and a popover hands such a press to the window it points at, where Escape closes
/// the overlay.
final class AppFilterTable: NSTableView {
    var onSpace: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        // Caps Lock and the function key change neither key.
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.charactersIgnoringModifiers == " ", modifiers.isEmpty {
            onSpace?()
        } else if event.keyCode == 53, modifiers.isEmpty {
            doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        } else {
            super.keyDown(with: event)
        }
    }
}

/// A row of the app filter: a checkbox, the app's icon and its name.
private final class AppFilterCellView: NSTableCellView {
    let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [checkbox, iconView, label])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: AppFilterViewController.iconPoints),
            iconView.heightAnchor.constraint(equalToConstant: AppFilterViewController.iconPoints),
        ])
        imageView = iconView
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var icon: NSImage? {
        get { iconView.image }
        set { iconView.image = newValue }
    }

    func configure(title: String, icon: NSImage?, isOn: Bool) {
        label.stringValue = title
        iconView.image = icon
        checkbox.state = isOn ? .on : .off
        checkbox.setAccessibilityLabel(title)
    }
}
