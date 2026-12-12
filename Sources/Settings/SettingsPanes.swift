import AppKit
import ServiceManagement

/// Builds the label-and-control grid used by every settings pane.
private func makeForm(_ rows: [[NSView]]) -> NSGridView {
    let grid = NSGridView(views: rows)
    grid.rowSpacing = 14
    grid.columnSpacing = 8
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    return grid
}

private func makeLabel(_ string: String) -> NSTextField {
    let label = NSTextField(labelWithString: string)
    label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
    return label
}

/// A checkbox with what is said under it, lined up with its title, as System Settings lines
/// up a checkbox's description.
private func makeCheckboxStack(_ checkbox: NSButton, under views: [NSView]) -> NSStackView {
    let stack = NSStackView(views: [checkbox] + views)
    stack.orientation = .vertical
    stack.alignment = .leading
    let bounds = NSRect(origin: .zero, size: checkbox.fittingSize)
    let indent = (checkbox.cell?.titleRect(forBounds: bounds).minX ?? 0) - checkbox.alignmentRectInsets.left
    for view in views {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: indent).isActive = true
    }
    return stack
}

private func makeNote(_ string: String) -> NSTextField {
    let note = NSTextField(wrappingLabelWithString: string)
    note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    note.textColor = .secondaryLabelColor
    note.preferredMaxLayoutWidth = 420
    return note
}

/// A settings pane: a titled tab whose content is centered with standard margins.
class SettingsPaneViewController: NSViewController {
    let services: AppServices

    init(services: AppServices, title: String, symbolName: String) {
        self.services = services
        super.init(nibName: nil, bundle: nil)
        self.title = title
        tabImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private(set) var tabImage: NSImage?

    /// The pane's content, built once by each subclass.
    func makeContent() -> NSView { NSView() }

    private static let width: CGFloat = 650
    private static let sideMargin: CGFloat = 32
    /// The widest that a pane's content may be.
    static let widestContent = width - 2 * sideMargin

    /// The content, inside the margins.
    private var content: NSView?
    private static let verticalMargin: CGFloat = 24

    override func loadView() {
        let content = makeContent()
        self.content = content
        content.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.verticalMargin),
            // Not equal: while the window shrinks to content that got shorter, the space
            // left is under the content, not between its rows.
            content.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -Self.verticalMargin),
            content.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: Self.sideMargin),
            container.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        view = container
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        fitWindowToContent()
    }

    /// Fits the window to the content after a part of it was shown or hidden while the
    /// pane is shown, keeping the window's top edge where it is.
    func fitWindowToContent() {
        // The pane's own fitting size keeps the height the window gave it; its content's
        // does not.
        guard isViewLoaded, let content else { return }
        let size = NSSize(width: view.frame.width, height: content.fittingSize.height + 2 * Self.verticalMargin)
        preferredContentSize = size
        guard let window = view.window else { return }
        let change = size.height - view.frame.height
        guard change != 0 else { return }
        var frame = window.frame
        frame.size.height += change
        frame.origin.y -= change
        window.setFrame(frame, display: true, animate: window.isVisible)
    }
}

/// Settings, General.
///
/// The reminder for a long pause is a notification, so it depends on the Notifications
/// permission, as System Settings' Date & Time makes "Set time zone automatically" depend
/// on Location Services: while notifications are turned off the checkbox is dimmed, keeps
/// its value, and a note under it says why, with a button to where they are turned on.
/// While the user has not decided, the checkbox is enabled: the system's request comes at
/// the first pause. While notifications are allowed without being shown on the desktop,
/// reminders still reach Notification Center, so the checkbox is enabled and the note says
/// what the user does not see.
final class GeneralSettingsViewController: SettingsPaneViewController {
    private let reminder = NSButton(checkboxWithTitle: "Remind me after recording has been paused for an hour", target: nil, action: nil)
    private let reminderNote = makeNote("")
    private let reminderButton = NSButton(title: "", target: nil, action: nil)
    private var observer: (any NSObjectProtocol)?

    /// What the note under the reminder says, or `nil` while it is hidden, for tests.
    var reminderAdvice: String? { reminderNote.isHidden ? nil : reminderNote.stringValue }
    /// The reminder's checkbox, for tests.
    var reminderCheckbox: NSButton { reminder }
    /// The button under the note, for tests.
    var reminderSettingsButton: NSButton { reminderButton }

    /// What the note under the reminder says in a state of the Notifications permission;
    /// `nil` where it says nothing.
    static func reminderAdvice(in state: PermissionState) -> String? {
        switch state {
        case .refused: "Notifications are turned off for Computer History."
        case .limited: Permission.notifications.advice(in: .limited)
        case .allowed, .notDecided: nil
        }
    }

    /// The button that opens the app's page in Notifications.
    static var reminderButtonTitle: String {
        let place = Permission.notifications.settingsPlace
        return place == SystemSettingsNames.systemSettings ? "Open \(place)…" : "Open \(place) Settings…"
    }

    override func makeContent() -> NSView {
        let login = NSButton(checkboxWithTitle: "Open Computer History at login", target: self, action: #selector(loginDidChange(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let dock = NSButton(checkboxWithTitle: "Show in Dock", target: self, action: #selector(dockDidChange(_:)))
        dock.state = services.preferences.showsInDock ? .on : .off
        reminder.target = self
        reminder.action = #selector(reminderDidChange(_:))
        reminder.state = services.preferences.remindsWhenPaused ? .on : .off
        reminderButton.target = self
        reminderButton.action = #selector(openNotificationSettings)
        reminderButton.controlSize = .small
        let reminderStack = makeCheckboxStack(reminder, under: [reminderNote, reminderButton])
        reminderStack.spacing = 4
        reminderStack.setCustomSpacing(6, after: reminderNote)
        let agents = NSButton(checkboxWithTitle: AgentServer.allowTitle, target: self, action: #selector(agentsDidChange(_:)))
        agents.state = services.preferences.allowsAgents ? .on : .off
        let command = NSTextField(labelWithString: AgentServer.command())
        command.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        command.isSelectable = true
        command.lineBreakMode = .byTruncatingMiddle
        command.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let copy = NSButton(title: "Copy", target: self, action: #selector(copyAgentCommand))
        copy.controlSize = .small
        let commandRow = NSStackView(views: [command, copy])
        commandRow.spacing = 8
        let agentsStack = makeCheckboxStack(agents, under: [
            makeNote("Agents on this Mac can search and read what Computer History recorded, except apps you excluded. They can’t change anything."),
            makeNote("To connect an agent, add this command to it as an MCP server:"),
            commandRow,
        ])
        commandRow.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
        updateReminder()
        observer = NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: services.permissions, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateReminder() }
        }
        return makeForm([
            [makeLabel("Login:"), login], [makeLabel("Application:"), dock], [makeLabel("Pause:"), reminderStack],
            [makeLabel("Audio:"), AudioSuggestionSettingsView(preferences: services.preferences)], [makeLabel("Agents:"), agentsStack],
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        services.permissions.check()
        updateReminder()
    }

    /// Shows the note and dims the checkbox as the Notifications permission says now. The
    /// window takes the new height of the pane, so that nothing under the note is cut off.
    private func updateReminder() {
        let state = services.permissions.state(of: .notifications)
        reminder.isEnabled = state != .refused
        let advice = Self.reminderAdvice(in: state)
        reminderNote.stringValue = advice ?? ""
        reminderButton.title = Self.reminderButtonTitle
        guard reminderNote.isHidden != (advice == nil) else { return }
        reminderNote.isHidden = advice == nil
        reminderButton.isHidden = advice == nil
        fitWindowToContent()
    }

    @objc private func openNotificationSettings() {
        services.permissions.allow(.notifications)
    }

    @objc private func agentsDidChange(_ sender: NSButton) {
        services.preferences.allowsAgents = sender.state == .on
    }

    @objc private func copyAgentCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AgentServer.command(), forType: .string)
    }

    @objc private func reminderDidChange(_ sender: NSButton) {
        services.preferences.remindsWhenPaused = sender.state == .on
    }

    @objc private func loginDidChange(_ sender: NSButton) {
        do {
            if sender.state == .on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
            presentError(error)
        }
    }

    @objc private func dockDidChange(_ sender: NSButton) {
        services.preferences.showsInDock = sender.state == .on
    }
}

final class ScreenSettingsViewController: SettingsPaneViewController, NSTableViewDataSource, NSTableViewDelegate {
    private struct Application {
        let bundleID: String
        let name: String
    }

    /// The side of an app's icon in the list, in points.
    static let iconPoints: CGFloat = 18

    private let catalog: AppCatalog
    private var applications: [Application] = []
    /// The row of each app, by bundle identifier as listed.
    private var rows: [String: Int] = [:]
    private let tableView = NSTableView()
    /// The style the rows' icons were last given in.
    private var shownStyle: AppCatalog.IconStyle?
    private var observations: [any NSObjectProtocol] = []
    private var appearanceObservation: NSKeyValueObservation?
    /// The list of apps, read once the pane is made, before it is shown.
    private var loading: Task<Void, Never>?

    init(services: AppServices, catalog: AppCatalog, title: String, symbolName: String) {
        self.catalog = catalog
        super.init(services: services, title: title, symbolName: symbolName)
        loading = Task { await loadApplications() }
    }

    isolated deinit {
        loading?.cancel()
        for observation in observations { NotificationCenter.default.removeObserver(observation) }
    }

    override func makeContent() -> NSView {
        let headline = makeLabel("Screen recordings are stored locally and never leave this Mac.")

        let column = NSTableColumn(identifier: ExcludedAppCellView.identifier)
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 28
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.widthAnchor.constraint(equalToConstant: 360).isActive = true
        scrollView.heightAnchor.constraint(equalToConstant: 170).isActive = true
        let excludeNote = makeNote("Select which apps you do not want recorded. Their windows are left out of every frame.")
        let exclude = NSStackView(views: [excludeNote, scrollView])
        exclude.orientation = .vertical
        exclude.alignment = .leading

        observations.append(NotificationCenter.default.addObserver(
            forName: AppCatalog.didDrawIconNotification, object: catalog, queue: nil
        ) { [weak self] notification in
            guard let bundleID = notification.userInfo?[AppCatalog.bundleIDKey] as? String,
                  let style = notification.userInfo?[AppCatalog.styleKey] as? AppCatalog.IconStyle else { return }
            MainActor.assumeIsolated { self?.iconDrawn(for: bundleID, style: style) }
        })
        // An icon is drawn for the appearance and the display it is shown in.
        appearanceObservation = tableView.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.styleMayHaveChanged() }
        }
        observations.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeBackingPropertiesNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let window = (notification.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let shown = self.view.window, window == ObjectIdentifier(shown) else { return }
                self.styleMayHaveChanged()
            }
        })

        let form = makeForm([[makeLabel("Exclude Apps:"), exclude]])
        let stack = NSStackView(views: [headline, form])
        stack.orientation = .vertical
        stack.spacing = 18
        return stack
    }

    // The pane's view is in its window only once it has appeared.
    override func viewDidAppear() {
        super.viewDidAppear()
        styleMayHaveChanged()
    }

    /// Waits until the list of apps has been read.
    func applicationsLoaded() async { await loading?.value }

    /// The apps in the folders that hold apps, read away from the main thread, and the
    /// excluded apps that are no longer there; this app is left out.
    private func loadApplications() async {
        let found = await catalog.folderApplications()
        guard !Task.isCancelled else { return }
        var names: [String: String] = [:]
        for application in found { names[application.bundleID] = application.name }
        for bundleID in services.preferences.excludedBundleIDs where names[bundleID] == nil { names[bundleID] = catalog.name(for: bundleID) }
        names[Bundle.main.bundleIdentifier ?? ""] = nil
        applications = names.map { Application(bundleID: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        rows = Dictionary(applications.enumerated().map { ($1.bundleID, $0) }) { first, _ in first }
        tableView.reloadData()
        drawIconsAhead()
    }

    /// The style icons are drawn in where the list is shown now; `nil` while it is in no window.
    private var iconStyle: AppCatalog.IconStyle? {
        guard isViewLoaded, tableView.window != nil else { return nil }
        return AppCatalog.IconStyle(points: Self.iconPoints, in: tableView)
    }

    /// When the appearance or the display changed the style icons are drawn in, the rows take
    /// icons of the new style.
    private func styleMayHaveChanged() {
        guard let style = iconStyle, style != shownStyle else { return }
        shownStyle = style
        tableView.reloadData()
        drawIconsAhead()
    }

    /// Has every listed app's icon drawn, in the order of the list, after those of the rows
    /// on screen, which ask for theirs first. A scroll then finds the icons ready.
    private func drawIconsAhead() {
        guard let iconStyle else { return }
        catalog.drawIcons(for: applications.map(\.bundleID), style: iconStyle)
    }

    private func iconDrawn(for bundleID: String, style: AppCatalog.IconStyle) {
        guard style == iconStyle, let row = rows[bundleID],
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ExcludedAppCellView else { return }
        cell.icon = catalog.drawnIcon(for: bundleID, style: style)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { applications.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let application = applications[row]
        let cell = tableView.makeView(withIdentifier: ExcludedAppCellView.identifier, owner: self) as? ExcludedAppCellView ?? {
            let cell = ExcludedAppCellView(iconPoints: Self.iconPoints)
            cell.checkbox.target = self
            cell.checkbox.action = #selector(exclusionDidChange(_:))
            return cell
        }()
        cell.name = application.name
        cell.checkbox.state = services.preferences.excludedBundleIDs.contains(application.bundleID) ? .on : .off
        let style = iconStyle
        shownStyle = style
        cell.icon = style.flatMap { catalog.drawnIcon(for: application.bundleID, style: $0) }
        if cell.icon == nil, let style { catalog.drawIcons(for: [application.bundleID], style: style, first: true) }
        return cell
    }

    @objc private func exclusionDidChange(_ sender: NSButton) {
        let row = tableView.row(for: sender)
        guard row >= 0 else { return }
        var excluded = services.preferences.excludedBundleIDs
        let bundleID = applications[row].bundleID
        if sender.state == .on { excluded.insert(bundleID) } else { excluded.remove(bundleID) }
        services.preferences.excludedBundleIDs = excluded
    }
}

final class StorageSettingsViewController: SettingsPaneViewController {
    private let usageLabel = NSTextField(labelWithString: "Calculating…")
    private var deletionObserver: (any NSObjectProtocol)?
    private let retention = NSPopUpButton()

    override func makeContent() -> NSView {
        retention.addItems(withTitles: RetentionPeriod.allCases.map(\.title))
        retention.selectItem(at: RetentionPeriod.allCases.firstIndex(of: services.preferences.retentionPeriod) ?? 0)
        retention.target = self
        retention.action = #selector(retentionDidChange)
        let retentionStack = NSStackView(views: [
            retention,
            makeNote("If you reduce the retention period, you will save more space. This will also limit how far back you can search."),
        ])
        retentionStack.orientation = .vertical
        retentionStack.alignment = .leading
        let delete = NSButton(title: "Delete All Data…", target: self, action: #selector(deleteAllData))
        delete.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        delete.imagePosition = .imageLeading
        return makeForm([
            [makeLabel("Current Disk Space Used:"), usageLabel],
            [makeLabel("Retention Period:"), retentionStack],
            [NSGridCell.emptyContentView, delete],
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshUsage()
        guard deletionObserver == nil else { return }
        // Old recordings are deleted a moment after the retention period changes.
        deletionObserver = NotificationCenter.default.addObserver(
            forName: .libraryDidDeleteRecordings, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshUsage() }
        }
    }

    private func refreshUsage() {
        Task {
            guard let statistics = try? await services.library.statistics() else { return }
            var string = ByteCountFormatter.string(fromByteCount: statistics.byteCount, countStyle: .file)
            if let earliest = statistics.earliestDate {
                string += "  (since \(earliest.formatted(date: .abbreviated, time: .omitted)))"
            }
            usageLabel.stringValue = string
        }
    }

    @objc private func retentionDidChange() {
        let period = RetentionPeriod.allCases[retention.indexOfSelectedItem]
        let previous = services.preferences.retentionPeriod
        guard period != previous else { return }
        guard period.cutoff() != nil else {
            services.preferences.retentionPeriod = period
            return
        }
        let alert = NSAlert()
        alert.messageText = "This will delete all data older than \(period.title). Are you sure you want to proceed?"
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: view.window!) { [self] response in
            if response == .alertFirstButtonReturn {
                services.preferences.retentionPeriod = period
                refreshUsage()
            } else {
                retention.selectItem(at: RetentionPeriod.allCases.firstIndex(of: previous) ?? 0)
            }
        }
    }

    @objc private func deleteAllData() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Are you sure you want to permanently delete all Computer History recordings?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Delete All Data")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: view.window!) { [self] response in
            guard response == .alertFirstButtonReturn else { return }
            Task {
                // Capture restarts on its own afterwards if it was enabled.
                await services.capture.shutDown()
                await services.audio.stop()
                await services.activity.shutDown()
                try? await services.library.deleteAll()
                await services.semanticIndex.reset()
                services.activity.start()
                services.capture.restart(after: .zero)
                services.audio.synchronize()
                refreshUsage()
            }
        }
    }
}

final class SearchSettingsViewController: SettingsPaneViewController {
    private let readiness = SearchReadinessView(width: 380)
    private var refreshTask: Task<Void, Never>?
    /// How often the counts are read again while the pane is shown.
    private static let refreshInterval: Duration = .seconds(2)

    override func makeContent() -> NSView {
        makeForm([
            [makeLabel("Search Model:"), ModelStatusView(store: services.searchModel, wording: .search, width: 380, offersDeletion: true)],
            [makeLabel("Picture Model:"), ModelStatusView(store: services.pictureModel, wording: .pictures, width: 380, offersDeletion: true)],
            [makeLabel("Ranking Model:"), ModelStatusView(store: services.rerankerModel, wording: .ranking, width: 380, offersDeletion: true)],
            [
                makeLabel("Transcription Model:"),
                ModelStatusView(store: services.transcriptionModel, wording: .transcription, width: 380, offersDeletion: true),
            ],
            [makeLabel("Status:"), readiness],
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                if let progress = try? await services.indexingProgress() { readiness.show(progress) }
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        refreshTask?.cancel()
        refreshTask = nil
    }
}

final class ShortcutsSettingsViewController: SettingsPaneViewController {
    override func makeContent() -> NSView {
        let preferences = services.preferences
        func row(_ title: String, _ shortcut: Shortcut?, default defaultShortcut: Shortcut, set: @escaping (Shortcut?) -> Void) -> [NSView] {
            let recorder = ShortcutRecorderButton(shortcut: shortcut, onChange: set)
            let restore = RestoreButton(title: "Restore Default") {
                recorder.shortcut = defaultShortcut
                set(defaultShortcut)
            }
            return [makeLabel(title), recorder, restore]
        }
        let scroll = NSButton(
            checkboxWithTitle: "Use Control + Option + Scroll to open Computer History", target: self, action: #selector(scrollDidChange(_:))
        )
        scroll.state = preferences.opensWithScrollGesture ? .on : .off
        let form = makeForm([
            row("Search Computer History:", preferences.timelineShortcut, default: .defaultTimeline) { preferences.timelineShortcut = $0 },
            row("Add Marker:", preferences.markerShortcut, default: .defaultMarker) { preferences.markerShortcut = $0 },
            [makeLabel("Scroll to open:"), scroll],
        ])
        form.mergeCells(inHorizontalRange: NSRange(location: 1, length: 2), verticalRange: NSRange(location: 2, length: 1))
        return form
    }

    @objc private func scrollDidChange(_ sender: NSButton) {
        services.preferences.opensWithScrollGesture = sender.state == .on
    }
}

/// A push button that runs a closure.
private final class RestoreButton: NSButton {
    private var handler: (() -> Void)?

    convenience init(title: String, handler: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.handler = handler
        target = self
        action = #selector(run)
    }

    @objc private func run() { handler?() }
}

final class PermissionsSettingsViewController: SettingsPaneViewController {
    private var rows: [(permission: Permission, status: NSTextField, symbol: NSImageView, note: NSTextField, button: NSButton)] = []

    /// What each row shows, for tests.
    var statuses: [String] { rows.map(\.status.stringValue) }
    /// What each row says under its name, for tests.
    var notes: [String] { rows.map(\.note.stringValue) }
    /// Each row's button, for tests.
    var allowButtons: [NSButton] { rows.map(\.button) }
    /// What the app cannot read on this Mac, whatever is allowed.
    private let unreadable = NSGridView()
    private var observer: (any NSObjectProtocol)?

    override func makeContent() -> NSView {
        // The names of the lists are long, so each permission is a block of its own: the
        // state's symbol, then the name with the state beside it, what it is for and the
        // button, all lined up after the symbol.
        let grid = NSGridView()
        grid.rowSpacing = 22
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        for permission in Permission.allCases {
            let symbol = NSImageView()
            symbol.setContentHuggingPriority(.required, for: .horizontal)
            let name = makeLabel(permission.settingsPlace)
            let status = NSTextField(labelWithString: "")
            status.textColor = .secondaryLabelColor
            let title = NSStackView(views: [name, status])
            title.spacing = 6
            title.alignment = .firstBaseline
            let button = NSButton(title: "", target: self, action: #selector(allow(_:)))
            button.tag = Permission.allCases.firstIndex(of: permission) ?? 0
            let note = makeNote(permission.purpose)
            note.preferredMaxLayoutWidth = 440
            let stack = NSStackView(views: [title, note, button])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 4
            stack.setCustomSpacing(10, after: note)
            grid.addRow(with: [symbol, stack])
            rows.append((permission, status, symbol, note, button))
        }
        let footnote = makeNote("Computer History keeps working without a permission and records what it can. Each permission is given in \(SystemSettingsNames.systemSettings).")
        footnote.preferredMaxLayoutWidth = 470
        unreadable.columnSpacing = 8
        unreadable.rowAlignment = .firstBaseline
        let symbol = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage())
        symbol.contentTintColor = .systemOrange
        let note = makeNote("Now Playing can’t be read on this version of macOS.")
        note.preferredMaxLayoutWidth = 440
        unreadable.addRow(with: [symbol, note])
        let stack = NSStackView(views: [grid, unreadable, footnote])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 24
        update()
        observer = NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: services.permissions, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        return stack
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        services.permissions.check()
        update()
    }

    private func update() {
        for row in rows {
            let isGranted = !services.permissions.missing.contains(row.permission)
            row.status.stringValue = isGranted ? "Allowed" : "Not Allowed"
            row.symbol.image = NSImage(
                systemSymbolName: isGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", accessibilityDescription: nil
            )
            row.symbol.contentTintColor = isGranted ? .systemGreen : .systemOrange
            let advice = row.permission.advice(in: services.permissions.state(of: row.permission))
            row.note.stringValue = [row.permission.purpose, advice].compactMap { $0 }.joined(separator: " ")
            // Allowing shows the system's request where it still shows one, else the list in
            // System Settings; what is allowed is taken away there.
            row.button.title = isGranted ? "Open \(SystemSettingsNames.systemSettings)" : "Allow…"
        }
        unreadable.isHidden = services.activity.canReadNowPlaying
    }

    @objc private func allow(_ sender: NSButton) {
        services.permissions.allow(Permission.allCases[sender.tag])
    }
}

/// The user's other devices whose activity macOS reported, with what tells one from another:
/// what the system says each is, its system's build, when its activity was reported and the
/// apps most used on it. macOS gives no device's name, so the user names each here.
final class DevicesSettingsViewController: SettingsPaneViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private enum Column: String, CaseIterable {
        case name, device, activity, apps

        var title: String {
            switch self {
            case .name: "Name"
            case .device: "Device"
            case .activity: "Activity"
            case .apps: "Most Used"
            }
        }

        var width: CGFloat {
            switch self {
            case .name: 150
            case .device: 120
            case .activity: 130
            case .apps: 160
            }
        }
    }

    private var devices: [ReportedDevice] = []
    private let tableView = NSTableView()
    private let emptyNote = makeNote("")

    /// What each row shows, column by column, for tests.
    var rows: [[String]] {
        devices.indices.map { row in Column.allCases.map { text(of: $0, row: row) } }
    }

    override func makeContent() -> NSView {
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            tableColumn.title = column.title
            tableColumn.width = column.width
            tableView.addTableColumn(tableColumn)
        }
        tableView.rowHeight = 40
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsColumnReordering = false
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.widthAnchor.constraint(equalToConstant: Self.widestContent).isActive = true
        scrollView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        // The apps column names apps once their names are known.
        NotificationCenter.default.addObserver(self, selector: #selector(appsDidChange), name: AppCatalog.didChangeNotification, object: AppCatalog.shared)
        let note = makeNote("macOS reports the activity of the devices signed in to your Apple Account, but not their names. Give each a name to tell them apart in a moment’s info.")
        note.preferredMaxLayoutWidth = Self.widestContent
        emptyNote.preferredMaxLayoutWidth = Self.widestContent
        let stack = NSStackView(views: [note, scrollView, emptyNote])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        return stack
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        Task { await reload() }
    }

    @objc private func appsDidChange() { tableView.reloadData() }

    /// Reads the devices from the library again.
    func reload() async {
        let reported = (try? await services.library.reportedDevices()) ?? []
        // This Mac is the one with a hardware identifier; it is named by the system.
        devices = reported.filter { $0.device.identifier == nil }.sorted { $0.interval.end > $1.interval.end }
        emptyNote.stringValue = devices.isEmpty
            ? "No other device’s activity has been reported. It is read with \(Permission.fullDiskAccess.settingsPlace) once you allow it."
            : ""
        emptyNote.isHidden = !devices.isEmpty
        tableView.reloadData()
    }

    /// A cell's text, with a quieter second line under it.
    private func text(of column: Column, row: Int) -> String {
        lines(of: column, row: row).joined(separator: "\n")
    }

    private func lines(of column: Column, row: Int) -> [String] {
        let reported = devices[row]
        switch column {
        case .name:
            return [reported.device.label ?? ""]
        case .device:
            return [MomentDescription.platformName(reported.device.platform)] + (reported.device.systemBuild.map { ["Build \($0)"] } ?? [])
        case .activity:
            let format = Date.FormatStyle.dateTime.month(.abbreviated).day()
            let start = reported.interval.start.formatted(format)
            let end = reported.interval.end.formatted(format)
            let records = reported.recordCount == 1 ? "1 record" : "\(reported.recordCount.formatted()) records"
            return [start == end ? start : "\(start) – \(end)", records]
        case .apps:
            return reported.applications.isEmpty ? ["None reported"] : reported.applications.prefix(2).map(AppCatalog.shared.name(for:))
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { devices.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier.rawValue, let column = Column(rawValue: identifier) else { return nil }
        let content: NSView
        if column == .name {
            let field = NSTextField(string: text(of: column, row: row))
            field.placeholderString = MomentDescription.platformName(devices[row].device.platform)
            field.delegate = self
            field.tag = row
            field.setAccessibilityLabel("Name")
            content = field
        } else {
            let lines = lines(of: column, row: row)
            let labels = lines.enumerated().map { index, line in
                let label = NSTextField(labelWithString: line)
                label.lineBreakMode = .byTruncatingTail
                label.toolTip = line
                if index > 0 {
                    label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                    label.textColor = .secondaryLabelColor
                }
                return label
            }
            // The identifier that the system's sync gives the device, for whoever needs to
            // tell two devices of one kind apart by it.
            if column == .device { labels.first?.toolTip = devices[row].device.syncIdentifier }
            let stack = NSStackView(views: labels)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 1
            content = stack
        }
        let cell = NSTableCellView()
        cell.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            content.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, devices.indices.contains(field.tag) else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = devices[field.tag].device
        Task {
            try? await services.library.setLabel(name, forDevice: device.id)
            await reload()
        }
    }
}
