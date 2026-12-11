import AppKit
import CoreGraphics

/// How the app asks the system about a permission, and has the system ask the user for
/// one. The app runs with `real`; a test gives its own, so that nothing it makes asks the
/// system or shows a request.
struct PermissionSystem {
    /// Whether the user lets the app have a permission, as the system says now.
    var state: (Permission) -> PermissionState
    /// Shows the system's request for the screen, which the system shows only the first
    /// time it is asked, and says whether the permission is given.
    var askForScreenRecording: () -> Bool
    /// Shows the system's request for the microphone when the user has not decided.
    var askForMicrophone: () async -> Void
    /// Shows the system's request for the user's contacts when the user has not decided.
    var askForContacts: () async -> Void
    /// Asks for a permission not given, or shows the list in System Settings where it is given.
    var request: (Permission) -> Void
    /// Whether System Settings runs, where the user gives and takes away permissions.
    var isSettingsOpen: () -> Bool

    static let real = PermissionSystem(
        state: \.state,
        askForScreenRecording: { CGRequestScreenCaptureAccess() },
        askForMicrophone: { await Permission.askForMicrophone() },
        askForContacts: { await Permission.askForContacts() },
        request: { $0.request() },
        isSettingsOpen: { !NSRunningApplication.runningApplications(withBundleIdentifier: PermissionMonitor.settingsBundleID).isEmpty }
    )
}
