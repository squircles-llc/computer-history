import AppKit

/// A table of apps in Settings, each row an icon and a name: the list of the apps the user
/// chose, in a pane, and the list of the apps to choose from, in the sheet that adds them.
/// Rows are selected as in any list of the system, several with Shift and Command, and a
/// typed name selects its row. Apps that share a name show their bundle identifiers under
/// it, which tell them apart.
///
/// No row waits for its icon: each is drawn once away from the main thread at the size, the
/// scale and the appearance shown (`AppCatalog.drawIcons`), the rows in sight first and every
/// other row after them, so a scroll finds them drawn.
final class SettingsAppTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("app")
    /// The side of an app's icon in the list, in points.
    static let iconPoints: CGFloat = 20

    let tableView: NSTableView = AppTableView()
    private(set) var applications: [AppCatalog.Application] = []
    /// The parts of each app's name that a search matched, by bundle identifier, set heavier.
    private var matches: [String: [Range<String.Index>]] = [:]

    /// What is being done about an app, by bundle identifier, shown in its row with a spinner.
    var activities: [String: String] = [:] {
        didSet {
            for (row, app) in applications.enumerated() where activities[app.bundleID] != oldValue[app.bundleID] {
                (tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SettingsListCellView)?.activity = activities[app.bundleID]
            }
        }
    }

    /// Replacing the rows can send selection changes for the old indexes. Only selections
    /// made after the new rows are in place are choices by the user.
    func show(_ apps: [AppCatalog.Application], selecting selected: Set<String>, matches: [String: [Range<String.Index>]] = [:]) {
        let notify = onSelectionChange
        onSelectionChange = {}
        defer { onSelectionChange = notify }
        applications = apps
        self.matches = matches
        rows = Dictionary(applications.enumerated().map { ($1.bundleID, $0) }) { first, _ in first }
        let names = Dictionary(grouping: applications) { $0.name.localizedLowercase }
        sharedNames = Set(names.filter { $0.value.count > 1 }.keys)
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(selected.compactMap { rows[$0] }), byExtendingSelection: false)
        drawIconsAhead()
    }

    /// Called when the selection changed.
    var onSelectionChange: () -> Void = {}
    /// Called by the Delete key, alone or with Command, and by the Edit menu's Delete.
    var onDelete: (() -> Void)? {
        get { (tableView as? AppTableView)?.onDelete }
        set { (tableView as? AppTableView)?.onDelete = newValue }
    }
    /// Whether a line parts each row from the next.
    private let showsSeparators: Bool
    private let icons: AppCatalog
    private var rows: [String: Int] = [:]
    /// The names, lowercased, that more than one app shown has.
    private var sharedNames: Set<String> = []
    /// The height of a row that has one line.
    private let rowHeight: CGFloat
    /// The style the rows' icons were last given in.
    private var shownStyle: AppCatalog.IconStyle?
    private var drawnObservation: (any NSObjectProtocol)?

    init(icons: AppCatalog, rowHeight: CGFloat, showsSeparators: Bool, label: String?) {
        self.icons = icons
        self.showsSeparators = showsSeparators
        self.rowHeight = rowHeight
        super.init()
        let column = NSTableColumn(identifier: Self.cellIdentifier)
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = rowHeight
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsTypeSelect = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(label)
        // An icon is drawn for the display and the appearance it is shown in.
        (tableView as? AppTableView)?.styleMayHaveChanged = { [weak self] in self?.styleMayHaveChanged() }
        drawnObservation = NotificationCenter.default.addObserver(forName: AppCatalog.didDrawIconNotification, object: icons, queue: nil) { [weak self] notification in
            guard let bundleID = notification.userInfo?[AppCatalog.bundleIDKey] as? String,
                  let style = notification.userInfo?[AppCatalog.styleKey] as? AppCatalog.IconStyle else { return }
            MainActor.assumeIsolated { self?.iconDrawn(for: bundleID, style: style) }
        }
    }

    isolated deinit {
        if let drawnObservation { NotificationCenter.default.removeObserver(drawnObservation) }
    }

    /// The selected apps, in the order shown.
    var selection: [String] { tableView.selectedRowIndexes.map { applications[$0].bundleID } }

    /// The row of an app.
    func row(of bundleID: String) -> Int? { rows[bundleID] }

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
        icons.drawIcons(for: applications.map(\.bundleID), style: iconStyle)
    }

    private func iconDrawn(for bundleID: String, style: AppCatalog.IconStyle) {
        guard style == iconStyle, let row = rows[bundleID],
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SettingsListCellView else { return }
        cell.icon = icons.drawnIcon(for: bundleID, style: style)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { applications.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let application = applications[row]
        let cell = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? SettingsListCellView
            ?? SettingsListCellView(identifier: Self.cellIdentifier, iconPoints: Self.iconPoints)
        cell.show(name: application.name, detail: detail(of: application), matches: matches[application.bundleID] ?? [])
        cell.activity = activities[application.bundleID]
        let style = iconStyle
        shownStyle = style
        cell.icon = style.flatMap { icons.drawnIcon(for: application.bundleID, style: $0) }
        if cell.icon == nil, let style { icons.drawIcons(for: [application.bundleID], style: style, first: true) }
        cell.showsSeparator = showsSeparators && row < applications.count - 1
        return cell
    }

    /// What tells an app from another of its name: its bundle identifier.
    func detail(of application: AppCatalog.Application) -> String? {
        sharedNames.contains(application.name.localizedLowercase) ? application.bundleID : nil
    }

    /// A row with a second line is as high as a row of a group with a note.
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        applications.indices.contains(row) && detail(of: applications[row]) != nil ? max(rowHeight, SettingsRowView.minimumHeight) : rowHeight
    }

    /// The height of every row shown.
    var contentHeight: CGFloat { applications.indices.reduce(0) { $0 + tableView(tableView, heightOfRow: $1) } }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? { applications[row].name }

    func tableViewSelectionDidChange(_ notification: Notification) { onSelectionChange() }
}

/// The table, which says when the window, the display or the appearance it is shown in may
/// have changed, and whose Delete key and Delete command go to the list that removes.
private final class AppTableView: NSTableView {
    var styleMayHaveChanged: () -> Void = {}
    var onDelete: (() -> Void)?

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

    override func keyDown(with event: NSEvent) {
        // Delete and Forward Delete, alone or with Command as in Finder.
        let deletes = [NSDeleteCharacter, NSBackspaceCharacter, NSDeleteFunctionKey]
        guard let onDelete, let key = event.charactersIgnoringModifiers?.unicodeScalars.first.map({ Int($0.value) }), deletes.contains(key),
              event.modifierFlags.isDisjoint(with: [.option, .control, .shift]) else { return super.keyDown(with: event) }
        onDelete()
    }

    @objc func delete(_ sender: Any?) { onDelete?() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(delete(_:)) ? onDelete != nil && isEnabled && !selectedRowIndexes.isEmpty : super.validateUserInterfaceItem(item)
    }
}
