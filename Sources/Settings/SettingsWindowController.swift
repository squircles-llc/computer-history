import AppKit

/// The Settings window: a sidebar of the panes with a search field, and the chosen pane
/// beside it, with Back and Forward in the toolbar. What it shows is declared in
/// `SettingsCatalog`; a pane's views are made when it is first opened.
final class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSUserInterfaceValidations {
    /// The widths System Settings has; the window's width is their sum and does not change.
    static let sidebarWidth: CGFloat = 232
    static let detailWidth: CGFloat = 508
    private static let minimumHeight: CGFloat = 440
    private static let navigationItem = NSToolbarItem.Identifier("navigation")
    private static let frameName = "Settings"

    let catalog: SettingsCatalog
    let sidebar: SettingsSidebarViewController
    /// The places opened, which Back and Forward go through.
    private(set) var history = SettingsHistory()
    private let preferences: Preferences
    private let motion: Motion
    private let clock: any Clock<Duration>
    private let detail = NSViewController()
    private var pageControllers: [SettingsPage.ID: SettingsPageViewController] = [:]
    /// What each place opened is called in the lists of Back and Forward.
    private var titles: [SettingsDestination: String] = [:]
    private let navigation: NSSegmentedControl
    private var indexing: Task<Void, Never>?

    init(services: AppServices, strings: SettingsStrings = .app, apps: AppCatalog = .shared) {
        preferences = services.preferences
        motion = services.motion
        clock = services.clock
        catalog = SettingsCatalog(services: services, strings: strings, apps: apps)
        sidebar = SettingsSidebarViewController(
            pages: catalog.pages, strings: strings, index: SettingsSearchIndex(entries: [], locale: strings.locale), currentPage: .general
        )
        let images = ["chevron.backward", "chevron.forward"].map { NSImage(systemSymbolName: $0, accessibilityDescription: nil) ?? NSImage() }
        // The initializer that takes the images sizes the control to them at once, which takes
        // some 11 ms of the window's first opening; the toolbar sizes it anyway.
        navigation = NSSegmentedControl()
        navigation.segmentCount = images.count
        navigation.trackingMode = .momentary
        navigation.action = #selector(navigate(_:))
        for (segment, image) in images.enumerated() { navigation.setImage(image, forSegment: segment) }
        navigation.segmentStyle = .separated
        for (segment, label) in [strings(.init("Back", comment: "A button or command that goes back to the view shown before: the back button of a page or of the Settings window, or the View menu’s command for Settings.")), strings(.init("Forward", comment: "A button or command that goes forward to the Settings pane shown after: the forward button of the Settings window, or the View menu’s command."))].enumerated() {
            navigation.setToolTip(label, forSegment: segment)
            navigation.setShowsMenuIndicator(false, forSegment: segment)
            (navigation.cell as? NSSegmentedCell)?.setTag(segment, forSegment: segment)
        }

        detail.view = NSView()
        let split = NSSplitViewController()
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.canCollapse = false
        sidebarItem.minimumThickness = Self.sidebarWidth
        sidebarItem.maximumThickness = Self.sidebarWidth
        sidebarItem.addTopAlignedAccessoryViewController(sidebar.makeSearchAccessory())
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = Self.detailWidth
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(detailItem)

        // The window is made as it will be: a change of its style or size after its content
        // is in costs a second layout.
        let size = NSSize(width: Self.sidebarWidth + Self.detailWidth, height: 640)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        // Its width is fixed: the green button zooms its height, as System Settings' does.
        window.collectionBehavior.insert(.fullScreenNone)
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: size.width, height: Self.minimumHeight)
        window.contentMaxSize = NSSize(width: size.width, height: .greatestFiniteMagnitude)
        split.view.frame = NSRect(origin: .zero, size: size)
        window.contentViewController = split
        window.setContentSize(size)
        super.init(window: window)
        navigation.target = self
        let toolbar = NSToolbar(identifier: "Settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        sidebar.onOpen = { [weak self] destination, title in self?.open(destination, title: title) }
        open(SettingsDestination(.general))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit { indexing?.cancel() }

    /// The place shown.
    var destination: SettingsDestination { history.current ?? SettingsDestination(.general) }

    /// The panes whose views have been made.
    var madePages: Set<SettingsPage.ID> { Set(pageControllers.keys) }

    /// The view controller of a pane, made when first asked for.
    func pageController(_ id: SettingsPage.ID) -> SettingsPageViewController {
        if let controller = pageControllers[id] { return controller }
        let controller = SettingsPageViewController(page: catalog.page(id), preferences: preferences, motion: motion, clock: clock)
        pageControllers[id] = controller
        return controller
    }

    /// Brings the window in front, at `destination` when one is given: a pane, or a row of
    /// a pane, which is scrolled to and marked.
    func show(through foreground: Foreground, at destination: SettingsDestination? = nil) {
        guard let window else { return }
        if let destination { open(destination) }
        if window.frameAutosaveName.isEmpty {
            // The window opens where the user left it, by the system's record of its frame.
            if !window.setFrameUsingName(Self.frameName) { window.center() }
            window.setFrameAutosaveName(Self.frameName)
        }
        readIndex()
        foreground.show(window)
    }

    /// Makes the search's index once the window is shown, first of what is declared, then
    /// also of the rows that come from data: the apps, the devices.
    private func readIndex() {
        indexing?.cancel()
        indexing = Task { [weak self, catalog] in
            let declared = catalog.entries, locale = catalog.strings.locale
            if self?.sidebar.index.count == 0 { self?.sidebar.index = await Task.detached { SettingsSearchIndex(entries: declared, locale: locale) }.value }
            let loaded = await catalog.loadedEntries()
            guard !Task.isCancelled else { return }
            self?.sidebar.index = await Task.detached { SettingsSearchIndex(entries: declared + loaded, locale: locale) }.value
        }
    }

    /// Waits until search knows the rows that come from data.
    func indexed() async {
        if indexing == nil { readIndex() }
        await indexing?.value
    }

    // MARK: - Places

    /// Opens a place and adds it to the places Back leads to.
    func open(_ destination: SettingsDestination, title: String? = nil) {
        titles[destination] = title ?? titles[destination] ?? catalog.page(destination.page).title
        history.visit(destination)
        show(destination)
    }

    private func show(_ destination: SettingsDestination) {
        let controller = pageController(destination.page)
        if detail.children.first !== controller {
            for child in detail.children {
                child.view.removeFromSuperview()
                child.removeFromParent()
            }
            detail.addChild(controller)
            controller.view.translatesAutoresizingMaskIntoConstraints = false
            detail.view.addSubview(controller.view)
            NSLayoutConstraint.activate([
                controller.view.topAnchor.constraint(equalTo: detail.view.topAnchor), controller.view.bottomAnchor.constraint(equalTo: detail.view.bottomAnchor),
                controller.view.leadingAnchor.constraint(equalTo: detail.view.leadingAnchor),
                controller.view.trailingAnchor.constraint(equalTo: detail.view.trailingAnchor),
            ])
        }
        window?.title = controller.page.title
        sidebar.currentPage = destination.page
        if let row = destination.row { Task { await controller.reveal(row) } }
        updateNavigation()
    }

    @objc func goBack(_ sender: Any?) { go(-1) }
    @objc func goForward(_ sender: Any?) { go(1) }

    /// Puts the insertion point in the search field.
    @objc func focusSearch(_ sender: Any?) { sidebar.focusSearch() }

    private func go(_ steps: Int) {
        guard let destination = history.go(steps) else { return }
        show(destination)
    }

    @objc private func navigate(_ sender: NSSegmentedControl) {
        go(sender.selectedSegment == 0 ? -1 : 1)
    }

    @objc private func goToPlace(_ sender: NSMenuItem) { go(sender.tag) }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(goBack(_:)): history.canGoBack
        case #selector(goForward(_:)): history.canGoForward
        default: true
        }
    }

    /// Sets the Back and Forward buttons to what the history allows; each has the list of
    /// the places it leads to, which a long press shows.
    private func updateNavigation() {
        for (segment, places, sign) in [(0, history.backList, -1), (1, history.forwardList, 1)] {
            navigation.setEnabled(!places.isEmpty, forSegment: segment)
            let menu = NSMenu()
            for (offset, place) in places.enumerated() {
                let item = NSMenuItem(title: titles[place] ?? catalog.page(place.page).title, action: #selector(goToPlace(_:)), keyEquivalent: "")
                item.target = self
                item.tag = sign * (offset + 1)
                menu.addItem(item)
            }
            navigation.setMenu(places.isEmpty ? nil : menu, forSegment: segment)
        }
    }

    // MARK: - Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, Self.navigationItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard itemIdentifier == Self.navigationItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.view = navigation
        item.label = catalog.strings(.init("Back/Forward", comment: "The name of the Settings window’s toolbar item that goes back and forward between panes, as the toolbar’s customization shows it."))
        item.isNavigational = true
        return item
    }
}
