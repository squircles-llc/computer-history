import Foundation
import ServiceManagement

/// The parts of the Mac that Settings reads and changes besides the app's own settings;
/// tests give their own.
struct SettingsSystem {
    /// Whether the app opens when the user logs in.
    var opensAtLogin: () -> Bool
    var setOpensAtLogin: (Bool) throws -> Void
    /// The apps in the folders that hold apps, read away from the main thread.
    var applications: @Sendable () -> [SettingsPage.Application]

    static var real: SettingsSystem {
        SettingsSystem(
            opensAtLogin: { SMAppService.mainApp.status == .enabled },
            setOpensAtLogin: { if $0 { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } },
            applications: {
                var found: [SettingsPage.Application] = []
                let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
                for folder in folders {
                    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasSuffix(".app") {
                        guard let bundle = Bundle(path: folder + "/" + name), let bundleID = bundle.bundleIdentifier else { continue }
                        let shown = FileManager.default.displayName(atPath: bundle.bundlePath).replacingOccurrences(of: ".app", with: "")
                        found.append(SettingsPage.Application(bundleID: bundleID, name: shown))
                    }
                }
                return found
            }
        )
    }
}
