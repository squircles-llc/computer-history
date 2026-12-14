import AppKit

/// How the app asks the system about a permission, has the system ask the user for one,
/// and shows where it is given. The app runs with `real`; a test gives its own, so that
/// nothing it makes asks the system, shows a request or opens System Settings.
struct PermissionSystem {
    /// Whether the user lets the app have a permission, as the system says now.
    var state: @MainActor (Permission) async -> PermissionState
    /// Shows the system's request for a permission (`Permission.ask()`).
    var ask: (Permission) async -> Void
    /// Opens the list in System Settings where a permission is given.
    var openSettings: (Permission) -> Void
    /// Whether System Settings runs, where the user gives and takes away permissions.
    var isSettingsOpen: () -> Bool

    /// - Parameter reader: Presses the row of System Settings that leads to a list no link
    ///   opens (`SystemSettingsRow`).
    static func real(reader: AccessibilityReader) -> PermissionSystem { PermissionSystem(
        state: { permission in await permission.readState() },
        ask: { await $0.ask() },
        openSettings: { permission in
            guard permission == .fullDiskAccess else { return _ = NSWorkspace.shared.open(permission.settingsURL) }
            SystemSettingsRow.open(permission.settingsURL, pressing: permission.settingsName, through: reader)
        },
        isSettingsOpen: isSystemSettingsOpen
    ) }

    /// Whether System Settings runs now, as the system's list of running apps says.
    static let isSystemSettingsOpen: () -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: PermissionMonitor.settingsBundleID).isEmpty
    }
}
