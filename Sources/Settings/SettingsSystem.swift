import Foundation
import ServiceManagement

/// The parts of the Mac that Settings reads and changes besides the app's own settings;
/// tests give their own.
struct SettingsSystem {
    /// Whether the app opens when the user logs in.
    var opensAtLogin: () -> Bool
    var setOpensAtLogin: (Bool) throws -> Void

    static var real: SettingsSystem {
        SettingsSystem(
            opensAtLogin: { SMAppService.mainApp.status == .enabled },
            setOpensAtLogin: { if $0 { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        )
    }
}
