import AppKit
import UniformTypeIdentifiers

/// The sheet that adds apps to a list of Settings, as System Settings adds to its lists: a
/// sentence that says what to select, a search field, the list of every app that is not
/// on the list yet, and the buttons "Cancel" and "Add". Several apps are selected with
/// Shift and Command, and a typed name selects its row. Return adds the selected apps,
/// Escape cancels, and a double click adds the app clicked. "Other…" opens the system's
/// panel for an app that is not listed. While the apps are read a spinner turns in the list's
/// place; a list with no app to add says so.
final class SettingsAddAppsViewController: NSViewController, NSSearchFieldDelegate {
    let table: SettingsAppTable
    let searchField = NSSearchField()
    let addButton: NSButton
    let cancelButton: NSButton
    let otherButton: NSButton
    let noResults: SettingsListPlaceholder
    private let list: SettingsPage.AppList
    private let completion: ([String]) -> Void
    /// Every app that can be added, by name.
    private(set) var candidates: [AppCatalog.Application] = []
    private var index: SettingsSearchIndex
    let spinner = NSProgressIndicator()
    /// Whether the apps have been read.
    private(set) var isRead = false
    private var loading: Task<Void, Never>?
    /// The app selected once the apps are read.
    private let preselected: String?

    /// - Parameters:
    ///   - selecting: An app to select once the list is read, by bundle identifier.
    ///   - completion: Called once with the apps to add, by bundle identifier, when the sheet
    ///     closes with any.
    init(list: SettingsPage.AppList, selecting: String? = nil, completion: @escaping ([String]) -> Void) {
        self.list = list
        self.preselected = selecting
        self.completion = completion
        table = SettingsAppTable(icons: list.icons, rowHeight: 28, showsSeparators: false, label: list.prompt)
        index = SettingsSearchIndex(entries: [], locale: list.strings.locale)
        addButton = NSButton(title: list.strings(SettingsAppList.addTitle), target: nil, action: nil)
        cancelButton = NSButton(title: list.strings(.cancel), target: nil, action: nil)
        otherButton = NSButton(title: list.strings(.init("Other…", comment: "In Settings, a button of the sheet that adds apps to a list, which opens a panel to choose an app that is not listed.")), target: nil, action: nil)
        noResults = SettingsListPlaceholder(text: "")
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let prompt = NSTextField(wrappingLabelWithString: list.prompt)
        prompt.isSelectable = false
        prompt.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.placeholderString = list.strings(.search)
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true

        let tableView = table.tableView
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.target = self
        tableView.doubleAction = #selector(addClicked)
        table.onSelectionChange = { [weak self] in self?.updateButtons() }
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.autohidesScrollers = true

        addButton.target = self
        addButton.action = #selector(add)
        addButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        otherButton.target = self
        otherButton.action = #selector(chooseOther)

        let view = NSView()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel(list.strings(.init("settings.loadingApps", defaultValue: "Loading", comment: "In Settings, what VoiceOver reads for the spinner of the sheet that adds apps to a list while it reads the apps.")))
        for subview in [prompt, searchField, scrollView, noResults, spinner, otherButton, cancelButton, addButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        let margin: CGFloat = 20
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 480), view.heightAnchor.constraint(equalToConstant: 420),
            searchField.topAnchor.constraint(equalTo: view.topAnchor, constant: margin),
            searchField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -margin),
            searchField.widthAnchor.constraint(equalToConstant: 180),
            prompt.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: margin),
            prompt.trailingAnchor.constraint(lessThanOrEqualTo: searchField.leadingAnchor, constant: -12),
            prompt.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: margin),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -margin),
            noResults.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            noResults.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor), noResults.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            addButton.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 16),
            addButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -margin),
            addButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -margin),
            cancelButton.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -8),
            cancelButton.firstBaselineAnchor.constraint(equalTo: addButton.firstBaselineAnchor),
            otherButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: margin),
            otherButton.firstBaselineAnchor.constraint(equalTo: addButton.firstBaselineAnchor),
        ])
        noResults.isHidden = true
        spinner.startAnimation(nil)
        self.view = view
        updateButtons()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        if loading == nil { loading = Task { [weak self] in await self?.load() } }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
    }

    /// Waits until the apps have been read.
    func loaded() async {
        _ = view
        if loading == nil { loading = Task { [weak self] in await self?.load() } }
        await loading?.value
    }

    /// Reads every app that can be on the screen, and lists those that are not on the list.
    private func load() async {
        let chosen = Set(list.chosen().map { $0.lowercased() })
        let own = Bundle.main.bundleIdentifier?.lowercased()
        candidates = await list.icons.applications().filter { !chosen.contains($0.bundleID.lowercased()) && $0.bundleID.lowercased() != own }
        index = SettingsSearchIndex(entries: candidates.map {
            .init(destination: SettingsDestination(.general, row: $0.bundleID), title: $0.name, page: "")
        }, locale: list.strings.locale)
        spinner.stopAnimation(nil)
        isRead = true
        filter()
        if let preselected, let row = table.row(of: preselected) {
            table.tableView.selectRowIndexes([row], byExtendingSelection: false)
            table.tableView.scrollRowToVisible(row)
            updateButtons()
        }
    }

    func controlTextDidChange(_ notification: Notification) { filter() }

    /// The Down Arrow key in the search field goes to the list.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.moveDown(_:)), !table.applications.isEmpty else { return false }
        view.window?.makeFirstResponder(table.tableView)
        if table.tableView.selectedRowIndexes.isEmpty { table.tableView.selectRowIndexes([0], byExtendingSelection: false) }
        return true
    }

    /// Shows the apps whose names the field's words match, by the matching of the
    /// window's search; all of them while the field is empty.
    private func filter() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            table.matches = [:]
            table.applications = candidates
        } else {
            let matches = Dictionary(index.results(for: query, limit: .max).compactMap { result in result.destination.row.map { ($0, result.matches) } }) { first, _ in first }
            table.matches = matches
            table.applications = candidates.filter { matches[$0.bundleID] != nil }
            table.tableView.reloadData()
        }
        // While the apps are read the spinner says so; then an empty list says why it is empty.
        noResults.text = query.isEmpty ? list.strings(Self.noAppsToAdd) : list.strings(Self.noResults)
        noResults.isHidden = !isRead || !table.applications.isEmpty
        updateButtons()
    }

    private static let noResults = LocalizedStringResource("No Results", comment: "In Settings, what the list of apps to add shows when its search finds nothing.")
    private static let noAppsToAdd = LocalizedStringResource("No Apps to Add", comment: "In Settings, what the sheet that adds apps to a list shows when every app is on the list already.")

    private func updateButtons() { addButton.isEnabled = !table.selection.isEmpty }

    private func close(adding added: [String]) {
        if presentingViewController != nil { dismiss(nil) }
        completion(added)
    }

    @objc private func add() {
        guard !table.selection.isEmpty else { return }
        close(adding: table.selection)
    }

    @objc private func addClicked() {
        let row = table.tableView.clickedRow
        guard table.applications.indices.contains(row) else { return }
        close(adding: [table.applications[row].bundleID])
    }

    @objc private func cancel() { close(adding: []) }

    /// Opens the system's panel for apps, at the folder of apps.
    @objc private func chooseOther() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = addButton.title
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.addApplications(at: panel.urls)
        }
    }

    /// Adds the apps in the bundles the user chose, by their bundle identifiers, and closes
    /// the sheet. A bundle without a bundle identifier cannot be told from another, so it
    /// is not added, and an alert says so; with no other bundle the sheet stays.
    func addApplications(at urls: [URL]) {
        var added: [String] = []
        var refused: [String] = []
        for url in urls {
            if let application = list.icons.application(at: url) { added.append(application.bundleID) } else { refused.append(FileManager.default.displayName(atPath: url.path)) }
        }
        if let message = Self.refusal(of: refused, strings: list.strings), let window = view.window {
            let alert = NSAlert()
            alert.messageText = message
            alert.addButton(withTitle: list.strings(.ok))
            Task { [weak self, ask = list.ask] in
                _ = await ask(alert, window)
                if !added.isEmpty { self?.close(adding: added) }
            }
        } else if !added.isEmpty {
            close(adding: added)
        }
    }

    /// What is said of the bundles that cannot be added; `nil` when there are none.
    static func refusal(of names: [String], strings: SettingsStrings) -> String? {
        guard !names.isEmpty else { return nil }
        let listed = names.map(LocalizedText.quoted).formatted(.list(type: .and).locale(strings.locale))
        return strings(.init(
            "\(listed) can’t be added because no bundle identifier was found.",
            comment: "In Settings, an alert after the user chose apps to add to a list. The placeholder is the name of one app in quotation marks, or several joined as a list. A bundle identifier is what macOS tells apps apart by."
        ))
    }
}
