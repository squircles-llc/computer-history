import Foundation
import OSLog

/// The names System Settings shows, read at run time from System Settings' own bundles in
/// the user's language, so that the app says what the user sees there even after macOS
/// renames something ("Accessibility" became "System & App Protection Override" in macOS
/// 27.3). None is copied into the app. A name the system no longer has is a fault in the
/// log, and the app then says less rather than guess the name.
///
/// The names are read once, the first time any is asked for. `load()` does that early,
/// away from the main thread, so that no menu or pane waits on reading a bundle.
nonisolated enum SystemSettingsNames {
    private static let log = Logger(subsystem: "llc.squircles.computer-history", category: "SystemSettingsNames")

    /// Where a name is, for the log and the documentation.
    struct Source: Sendable {
        let bundlePath: String
        let table: String
        let key: String
    }

    static let settingsPath = "/System/Applications/System Settings.app"
    static let privacyPath = "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex"
    static let notificationsPath = "/System/Library/ExtensionKit/Extensions/NotificationsSettings.appex"

    /// The name of System Settings, as the Finder and the Dock show it.
    static var systemSettings: String { names.systemSettings }

    /// The name of the Privacy & Security pane; `nil` when the system has none.
    static var privacyAndSecurity: String? { names.privacyAndSecurity }

    /// The name of a permission's list in Privacy & Security, or of the Notifications
    /// pane; `nil` when the system has none.
    static func privacyList(_ permission: Permission) -> String? { names.lists[permission] ?? nil }

    /// The name of the list of apps in Privacy & Security that says what files and folders
    /// each may read, where Full Disk Access is given; `nil` when the system has none.
    static var filesAndFolders: String? { names.filesAndFolders }

    /// Where the name of the Files & Folders list is read.
    static let filesAndFoldersSource = Source(bundlePath: privacyPath, table: "Localizable", key: "FILE_ACCESS_COMBINED")

    /// The name of the checkbox on an app's page in Notifications that shows its
    /// notifications on the desktop as they arrive; `nil` when the system has none.
    static var notificationsOnDesktop: String? { names.notificationsOnDesktop }

    /// Where the name of that checkbox is read.
    static let notificationsOnDesktopSource = Source(bundlePath: notificationsPath, table: "Localizable", key: "Desktop")

    /// Where each permission's list name is read.
    static func source(of permission: Permission) -> Source {
        func list(_ key: String) -> Source { Source(bundlePath: privacyPath, table: "Localizable", key: key) }
        return switch permission {
        case .screenRecording: list("SCREEN_CAPTURE_HEADER")
        case .accessibility: list("ACCESSIBILITY")
        case .microphone: list("MICROPHONE")
        case .systemAudio: list("AUDIO_CAPTURE_HEADER")
        case .fullDiskAccess: list("ALL_FILES")
        case .contacts: list("CONTACTS")
        // A pane of its own, with a bundle of its own.
        case .notifications: Source(bundlePath: notificationsPath, table: "InfoPlist", key: "CFBundleDisplayName")
        }
    }

    /// Reads every name now, if not read yet.
    static func load() { _ = names }

    private struct Names: Sendable {
        let systemSettings: String
        let privacyAndSecurity: String?
        let filesAndFolders: String?
        let notificationsOnDesktop: String?
        let lists: [Permission: String?]
    }

    private static let names: Names = {
        var bundles: [String: Bundle] = [:]
        for path in [privacyPath, notificationsPath] {
            bundles[path] = Bundle(path: path)
            if bundles[path] == nil { log.fault("System Settings has no bundle at \(path, privacy: .public)") }
        }
        func string(_ source: Source) -> String? {
            // A bundle gives back the key when its table has no such string, so a string that
            // is its own key ("Desktop") is asked for with a value no string has.
            let absent = "\u{0}"
            guard let value = bundles[source.bundlePath]?.localizedString(forKey: source.key, value: absent, table: source.table),
                  value != absent, !value.isEmpty else {
                log.fault("System Settings has no \(source.table, privacy: .public) string \(source.key, privacy: .public) in \(source.bundlePath, privacy: .public)")
                return nil
            }
            return value
        }
        let pane = string(Source(bundlePath: privacyPath, table: "InfoPlist", key: "CFBundleDisplayName"))
        // The name of an app is what the system shows for it, from its Info.plist in the
        // user's language; the file name is only the last resort.
        let settingsURL = URL(fileURLWithPath: settingsPath)
        let settings = Bundle(url: settingsURL)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        if settings == nil { log.fault("System Settings has no display name at \(settingsPath, privacy: .public)") }
        return Names(
            systemSettings: settings ?? settingsURL.deletingPathExtension().lastPathComponent,
            privacyAndSecurity: pane,
            filesAndFolders: string(filesAndFoldersSource),
            notificationsOnDesktop: string(notificationsOnDesktopSource),
            lists: Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, string(source(of: $0))) })
        )
    }()
}
