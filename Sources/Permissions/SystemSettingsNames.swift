import Foundation
import OSLog

/// The names System Settings shows, read at run time from System Settings' own bundles in
/// the language the app runs in (`SystemString.lookUp`), so that the app says what the user sees there even after macOS
/// renames something ("Accessibility" became "System & App Protection Override" in macOS
/// 27.3). None is copied into the app. A name the system no longer has is a fault in the
/// log, and the app then says less rather than guess the name.
///
/// The names are read once, the first time any is asked for. `load()` does that early,
/// away from the main thread, so that no menu or pane waits on reading a bundle.
nonisolated enum SystemSettingsNames {
    private static let log = Logger(subsystem: "llc.squircles.computer-history", category: "SystemSettingsNames")

    typealias Source = SystemString.Source

    static let settingsPath = "/System/Applications/System Settings.app"
    static let privacyPath = "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex"
    static let notificationsPath = "/System/Library/ExtensionKit/Extensions/NotificationsSettings.appex"
    static let storagePath = "/System/Library/ExtensionKit/Extensions/Storage.appex"
    /// The Storage pane, where the user sees what fills the disk and frees space.
    static let storageURL = URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!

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

    /// The name of the Storage pane, in the language the app runs in.
    static var storage: String? { names.storage }

    /// The name of the list of apps in Privacy & Security that says which other apps each may
    /// control; `nil` when the system has none.
    static var automation: String? { names.automation }

    /// Where the name of the Automation list is read.
    static let automationSource = Source(location: .path(privacyPath), table: "Localizable", key: "AUTOMATION")

    /// Where the name of the Files & Folders list is read.
    static let filesAndFoldersSource = Source(location: .path(privacyPath), table: "Localizable", key: "FILE_ACCESS_COMBINED")

    /// Where each permission's list name is read.
    static func source(of permission: Permission) -> Source {
        func list(_ key: String) -> Source { Source(location: .path(privacyPath), table: "Localizable", key: key) }
        return switch permission {
        case .screenRecording: list("SCREEN_CAPTURE_HEADER")
        case .accessibility: list("ACCESSIBILITY")
        case .microphone: list("MICROPHONE")
        case .systemAudio: list("AUDIO_CAPTURE_HEADER")
        case .fullDiskAccess: list("ALL_FILES")
        case .contacts: list("CONTACTS")
        // A pane of its own, with a bundle of its own.
        case .notifications: Source(location: .path(notificationsPath), table: "InfoPlist", key: "CFBundleDisplayName")
        }
    }

    /// Reads every name now, if not read yet.
    static func load() { _ = names }

    private struct Names: Sendable {
        let systemSettings: String
        let privacyAndSecurity: String?
        let filesAndFolders: String?
        let storage: String?
        let automation: String?
        let lists: [Permission: String?]
    }

    private static let names: Names = {
        func string(_ source: Source) -> String? {
            if let value = SystemString.lookUp(source) { return value }
            // System Settings shows itself in the user's next language when it lacks the app's;
            // so does the app. Only a string missing in every language is a fault.
            let absent = "\u{0}"
            if let value = source.bundle?.localizedString(forKey: source.key, value: absent, table: source.table), value != absent, !value.isEmpty {
                return value
            }
            // A bundle's InfoPlist table holds only the languages that differ from its Info.plist
            // (System Settings' tables have no English), so the Info.plist's own value is the
            // word in the bundle's development language.
            guard source.table == "InfoPlist", let value = source.bundle?.infoDictionary?[source.key] as? String, !value.isEmpty else {
                log.fault("System Settings has no string at \(source.description, privacy: .public)")
                return nil
            }
            return value
        }
        let pane = string(Source(location: .path(privacyPath), table: "InfoPlist", key: "CFBundleDisplayName"))
        // The name of an app is what the system shows for it, from its Info.plist in the
        // language asked for; the file name is only the last resort.
        let settingsURL = URL(fileURLWithPath: settingsPath)
        let settings = string(Source(location: .path(settingsPath), table: "InfoPlist", key: "CFBundleDisplayName"))
        return Names(
            systemSettings: settings ?? settingsURL.deletingPathExtension().lastPathComponent,
            privacyAndSecurity: pane,
            filesAndFolders: string(filesAndFoldersSource),
            storage: string(Source(location: .path(storagePath), table: "InfoPlist", key: "CFBundleDisplayName")),
            automation: string(automationSource),
            lists: Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, string(source(of: $0))) })
        )
    }()
}
