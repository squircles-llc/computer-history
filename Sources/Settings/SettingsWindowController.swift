import AppKit

/// The Settings window: one toolbar tab per pane.
final class SettingsWindowController: NSWindowController {
    init(services: AppServices) {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        let panes: [SettingsPaneViewController] = [
            GeneralSettingsViewController(services: services, title: "General", symbolName: "gearshape"),
            ScreenSettingsViewController(services: services, catalog: .shared, title: "Screen", symbolName: "display"),
            StorageSettingsViewController(services: services, title: "Storage", symbolName: "externaldrive"),
            SearchSettingsViewController(services: services, title: "Search", symbolName: "magnifyingglass"),
            DevicesSettingsViewController(services: services, title: "Devices", symbolName: "laptopcomputer.and.iphone"),
            PermissionsSettingsViewController(services: services, title: "Permissions", symbolName: "hand.raised"),
            ShortcutsSettingsViewController(services: services, title: "Shortcuts", symbolName: "keyboard"),
        ]
        for pane in panes {
            let item = NSTabViewItem(viewController: pane)
            item.label = pane.title ?? ""
            item.image = pane.tabImage
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.title = "Settings"
        window.toolbarStyle = .preference
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(through foreground: Foreground) {
        guard let window else { return }
        if !window.isVisible { window.center() }
        foreground.show(window)
    }
}
