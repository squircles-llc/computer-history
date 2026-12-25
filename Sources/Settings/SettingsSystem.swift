import AppKit
import OSLog
import ServiceManagement

/// The parts of the Mac that Settings reads and changes besides the app's own settings;
/// tests give their own.
struct SettingsSystem {
    /// Shows an alert as a sheet of a window and gives the button pressed.
    typealias Ask = @MainActor (NSAlert, NSWindow) async -> NSApplication.ModalResponse

    /// Whether the app opens when the user logs in.
    var opensAtLogin: () -> Bool
    var setOpensAtLogin: (Bool) throws -> Void
    /// The hardware identifier of this Mac, which tells it from the Mac a library or the
    /// settings came from.
    var thisMac: () -> String
    /// The Privacy & Security pane's own icon, in the system's current icon style.
    var privacyIcon: () -> NSImage? = { nil }
    /// How Settings asks before it does what can't be undone, and tells what went wrong.
    var ask: Ask = Self.sheet

    /// An alert as a sheet of the window, answered by the user.
    static let sheet: Ask = { alert, window in
        await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
    }

    static var real: SettingsSystem {
        SettingsSystem(
            opensAtLogin: { SMAppService.mainApp.status == .enabled },
            setOpensAtLogin: { if $0 { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } },
            thisMac: { DeviceIdentity.current.identifier },
            privacyIcon: {
                guard Bundle(path: SystemSettingsNames.privacyPath) != nil else {
                    Logger(subsystem: "Settings", category: "SettingsSystem").fault("The Privacy & Security pane is missing. Using the privacy symbol in Settings.")
                    return nil
                }
                return NSWorkspace.shared.icon(forFile: SystemSettingsNames.privacyPath)
            }
        )
    }
}
