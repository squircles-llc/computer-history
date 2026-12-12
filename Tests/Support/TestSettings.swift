import AppKit
@testable import App

/// A pane of Settings as the window shows it, in a window of its own that is never shown.
@MainActor func settingsPane(_ id: SettingsPage.ID, services: AppServices) -> (pane: SettingsPageViewController, window: NSWindow) {
    let pane = SettingsPageViewController(page: SettingsCatalog(services: services).page(id), preferences: services.preferences)
    let window = NSWindow(contentViewController: pane)
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: SettingsWindowController.detailWidth, height: 600))
    return (pane, window)
}
