import AppKit

/// How the app asks the system about a permission, has the system ask the user for one,
/// and shows where it is given. The app runs with `real`; a test gives its own, so that
/// nothing it makes asks the system, shows a request or opens System Settings.
struct PermissionSystem {
    /// Whether the user lets the app have a permission, as the system says now.
    var state: (Permission) -> PermissionState
    /// Shows the system's request for a permission (`Permission.ask()`).
    var ask: (Permission) async -> Void
    /// Opens the list in System Settings where a permission is given, or, for none, the
    /// pane that holds the lists.
    var openSettings: (Permission?) -> Void
    /// Whether System Settings runs, where the user gives and takes away permissions.
    var isSettingsOpen: () -> Bool
    /// Shows the system's request to let the app control another app, by its process
    /// (`BrowserScripting.askToControl`), and waits for the answer.
    var askToControl: (pid_t) async -> Void
    /// Opens the list in System Settings where the user lets the app control other apps.
    var openControlSettings: () -> Void

    static let real = PermissionSystem(
        state: \.state,
        ask: { await $0.ask() },
        openSettings: { NSWorkspace.shared.open($0?.settingsURL ?? Permission.privacySettingsURL) },
        isSettingsOpen: { !NSRunningApplication.runningApplications(withBundleIdentifier: PermissionMonitor.settingsBundleID).isEmpty },
        askToControl: { processID in await Task.detached(priority: .userInitiated) { _ = BrowserScripting.askToControl(processID) }.value },
        openControlSettings: { NSWorkspace.shared.open(Permission.controlSettingsURL) }
    )
}
