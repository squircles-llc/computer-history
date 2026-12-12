import AppKit

/// One pane of Settings: the groups of a `SettingsPage`, one under the other in a scroll
/// view that runs under the toolbar. It is made when the pane is first opened.
final class SettingsPageViewController: NSViewController {
    /// The space around the groups and between them.
    static let margin: CGFloat = 20

    let page: SettingsPage
    private let preferences: Preferences
    /// How a row that was looked for is marked, and the clock the mark's moment is on.
    private let motion: Motion
    private let clock: any Clock<Duration>
    private(set) var groupViews: [SettingsGroupView] = []
    private let scrollView = NSScrollView()
    private let document = Document()
    private var observers: [any NSObjectProtocol] = []
    private var loading: Task<Void, Never>?

    /// A document that begins at the top.
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    init(page: SettingsPage, preferences: Preferences, motion: Motion, clock: any Clock<Duration>) {
        self.page = page
        self.preferences = preferences
        self.motion = motion
        self.clock = clock
        super.init(nibName: nil, bundle: nil)
        title = page.title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        loading?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Every row the pane shows now.
    var rowViews: [SettingsRowView] { groupViews.flatMap(\.rowViews) }

    /// Called after a row stored a text, such as a device's name.
    var onCommit: () -> Void = {}

    func rowView(_ id: String) -> SettingsRowView? { rowViews.first { $0.row.id == id } }

    override func loadView() {
        groupViews = page.groups.map { SettingsGroupView(group: $0, pageTitle: page.title) }
        let stack = NSStackView(views: groupViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Self.margin
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        scrollView.backgroundColor = .controlBackgroundColor
        let clip = scrollView.contentView
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor), document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: Self.margin),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -Self.margin),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: Self.margin),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -Self.margin),
        ])
        NSLayoutConstraint.activate(groupViews.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        view = scrollView
        clip.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showEdgeSeparatorWhileScrolled() }
        })
        for group in groupViews {
            group.onCommit = { [weak self] in
                self?.load()
                self?.onCommit()
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.groupViews.forEach { $0.refresh() } }
        })
        for (name, object) in page.refreshes {
            observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.groupViews.forEach { $0.refresh() }
                    self?.load()
                }
            })
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        showEdgeSeparatorWhileScrolled()
    }

    /// Whether rows are under the toolbar now.
    var isScrolledUnderToolbar: Bool { scrollView.contentView.bounds.minY > -scrollView.contentInsets.top + 0.5 }

    /// Lets the system draw its line under the toolbar only while rows are under it. The
    /// toolbar gives the pane's scroll view the hard edge, whose line the system shows at
    /// rest too; the part that draws it (`NSScrollPocket`, not in the SDK) is told when.
    /// Where the part is not found the line stays as the system shows it.
    private func showEdgeSeparatorWhileScrolled() {
        let key = "allowsSeparator"
        for pocket in scrollView.subviews where pocket.className == "NSScrollPocket" && pocket.responds(to: NSSelectorFromString(key)) {
            if (pocket.value(forKey: key) as? Bool) != isScrolledUnderToolbar { pocket.setValue(isScrolledUnderToolbar, forKey: key) }
        }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        page.willAppear()
        groupViews.forEach { $0.refresh() }
        rowViews.forEach { $0.paneWillAppear() }
        load()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        rowViews.forEach { $0.paneDidDisappear() }
        page.didDisappear()
    }

    /// Reads the rows that come from data again, one reading after the other.
    private func load() {
        let previous = loading
        loading = Task { [weak self] in
            await previous?.value
            for group in self?.groupViews ?? [] where !Task.isCancelled { await group.load() }
        }
    }

    /// Waits until the rows that come from data have been read.
    func loaded() async {
        _ = view
        if loading == nil { load() }
        await loading?.value
    }

    /// Scrolls the rows to where they can be seen and marks each for a moment, as one row is
    /// (`reveal(_:)` of one identifier): the first is brought into view, the rest are marked.
    func reveal(_ ids: [String]) async {
        guard let first = ids.first else { return }
        await reveal(first)
        guard !Task.isCancelled, view.window != nil else { return }
        for id in ids.dropFirst() {
            guard let row = rowView(id), !row.isHiddenOrHasHiddenAncestor else { continue }
            row.flash(motion: motion, clock: clock)
        }
    }

    /// Scrolls the row to where it can be seen and marks it for a moment.
    /// Does nothing once the task that asks is cancelled, or while the pane is not in a window:
    /// another place opened while the rows were read.
    func reveal(_ id: String) async {
        await loaded()
        guard !Task.isCancelled, view.window != nil else { return }
        view.layoutSubtreeIfNeeded()
        // What is not shown now is not scrolled to: the pane alone opens.
        if let row = rowView(id) {
            guard !row.isHiddenOrHasHiddenAncestor else { return }
            show(row.bounds, of: row)
            row.flash(motion: motion, clock: clock)
            return
        }
        for group in groupViews {
            // A group is found for what can be added to its list.
            if group.group.id == id {
                guard !group.isHidden else { return }
                show(group.bounds, of: group)
                return
            }
            // A list is found by its own identifier, as the place the command that adds to it leaves.
            if let list = group.apps, list.list.id == id {
                show(list.view.bounds, of: list.view)
                return
            }
            // An app that is not on a list is added from its sheet, where it is selected.
            if let list = group.apps, let bundleID = list.list.added(byRowID: id) {
                show(group.bounds, of: group)
                list.add(selecting: bundleID)
                return
            }
            // A row of a list is a row of its table.
            guard let list = group.apps, let row = list.row(withID: id) else { continue }
            show(list.tableView.rect(ofRow: row), of: list.tableView)
            (list.tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? SettingsListCellView)?.flash(motion: motion, clock: clock)
        }
    }

    /// Brings a rectangle of a view of the document to the middle of what shows, unless all
    /// of it shows already.
    private func show(_ rect: NSRect, of view: NSView) {
        let target = document.convert(rect, from: view)
        let clip = scrollView.contentView
        let top = scrollView.contentInsets.top
        let shown = NSRect(x: 0, y: clip.bounds.minY + top, width: clip.bounds.width, height: clip.bounds.height - top)
        guard !shown.contains(target) else { return }
        let last = max(document.frame.height - clip.bounds.height, -top)
        let y = min(max(target.midY - shown.height / 2 - top, -top), last)
        clip.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(clip)
    }
}
