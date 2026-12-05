import AppKit

/// The list of recorded apps shown from the search panel's Apps button, each with a
/// checkbox, for choosing which apps to search in.
///
/// It is a popover with a table instead of a menu, because a choice of several things
/// should stay open while they are being ticked, which a menu does not.
final class AppFilterViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    /// Called with the chosen bundle identifiers whenever the choice changes. An empty
    /// set means every app.
    var onChange: ((Set<String>) -> Void)?

    private let applications: [(bundleID: String, name: String)]
    private var selection: Set<String>
    private let tableView = NSTableView()

    private static let rowHeight: CGFloat = 26
    private static let width: CGFloat = 240
    private static let maximumVisibleRowCount = 14
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("app")

    init(applications: [(bundleID: String, name: String)], selection: Set<String>) {
        self.applications = applications
        self.selection = selection
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        tableView.addTableColumn(NSTableColumn(identifier: Self.cellIdentifier))
        tableView.headerView = nil
        tableView.style = .inset
        tableView.rowHeight = Self.rowHeight
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        // A click anywhere on a row ticks it, not only one on the small checkbox.
        tableView.target = self
        tableView.action = #selector(rowClicked)

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        view = scrollView
        let visibleRowCount = min(numberOfRows(in: tableView), Self.maximumVisibleRowCount)
        // An inset table pads itself above its first row but not below its last, so
        // the same space is added under the list, as part of what scrolls. The padding
        // is measured from the table instead of assumed.
        tableView.reloadData()
        let padding = tableView.rect(ofRow: 0).minY
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: padding, right: 0)
        preferredContentSize = NSSize(
            width: Self.width, height: tableView.rect(ofRow: visibleRowCount - 1).maxY + padding
        )
    }

    // The first row stands for all apps; the apps follow.
    func numberOfRows(in tableView: NSTableView) -> Int { applications.count + 1 }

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
                title: "All Apps", icon: NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil),
                isOn: selection.isEmpty
            )
        } else {
            let application = applications[row - 1]
            cell.configure(
                title: application.name, icon: AppCatalog.shared.icon(for: application.bundleID),
                isOn: selection.contains(application.bundleID)
            )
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
            let bundleID = applications[row - 1].bundleID
            if selection.remove(bundleID) == nil { selection.insert(bundleID) }
        }
        tableView.reloadData()
        onChange?(selection)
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
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
        ])
        imageView = iconView
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, icon: NSImage?, isOn: Bool) {
        label.stringValue = title
        iconView.image = icon
        checkbox.state = isOn ? .on : .off
        checkbox.setAccessibilityLabel(title)
    }
}
