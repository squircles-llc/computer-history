import Foundation
import OSLog
import Synchronization

/// The names System Settings shows, read at run time from System Settings' own bundles in
/// the language System Settings shows itself in, so that the app says what the user sees
/// there even after macOS renames something ("Accessibility" became "System & App Protection
/// Override" in macOS 27.3), and when the user gave System Settings or this app a language of
/// its own (System Settings, General, Language & Region, Applications). None is copied into
/// the app. A name the system no longer has is a fault in the log, and the app then says less
/// rather than guess the name.
///
/// The names are read the first time any is asked for, and again when System Settings'
/// language has changed. `load()` reads them early, away from the main thread, so that no
/// menu or pane waits on reading a bundle.
nonisolated enum SystemSettingsNames {
    private static let log = Logger(subsystem: "llc.squircles.computer-history", category: "SystemSettingsNames")

    typealias Source = SystemString.Source

    static let settingsPath = "/System/Applications/System Settings.app"
    static let settingsBundleID = "com.apple.systempreferences"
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

    /// The name of the Storage pane; `nil` when the system has none.
    static var storage: String? { names.storage }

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

    /// The names in one language.
    struct Names: Sendable, Equatable {
        let language: String
        let systemSettings: String
        let privacyAndSecurity: String?
        let storage: String?
        let lists: [Permission: String?]
    }

    /// The language System Settings shows itself in: the first of its user's languages that
    /// it has. `languages` are the languages the user gave System Settings, else the Mac's.
    static func language(for languages: [String]) -> String {
        let localizations = Bundle(path: settingsPath)?.localizations ?? []
        return Bundle.preferredLocalizations(from: localizations, forPreferences: languages).first ?? languages.first ?? "en"
    }

    /// The user's languages for System Settings: its own where the user gave it some, else
    /// the Mac's. Read from the stored preferences alone, so that languages given to this
    /// app's process (`-AppleLanguages` among its arguments) are not taken for System
    /// Settings'.
    static var settingsLanguages: [String] {
        func stored(_ domain: CFString) -> [String]? {
            CFPreferencesCopyValue("AppleLanguages" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String]
        }
        return stored(settingsBundleID as CFString) ?? stored(kCFPreferencesAnyApplication) ?? Locale.preferredLanguages
    }

    /// The names as System Settings shows them now.
    private static var names: Names {
        let language = language(for: settingsLanguages)
        return cache.withLock { cached in
            if let cached, cached.language == language { return cached }
            let names = names(in: language)
            cached = names
            return names
        }
    }

    private static let cache = Mutex<Names?>(nil)

    /// The names as System Settings shows them in `language`, one of its localizations. Each
    /// of its panes takes the nearest language it has, as System Settings does.
    static func names(in language: String) -> Names {
        func string(_ source: Source) -> String? {
            if let bundle = source.bundle,
               let localization = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: [language]).first,
               let value = SystemString.string(source, in: bundle, localization: localization) ?? SystemString.string(source, in: bundle, localization: bundle.developmentLocalization ?? "en") {
                return value
            }
            log.fault("System Settings has no string at \(source.description, privacy: .public)")
            return nil
        }
        let pane = string(Source(location: .path(privacyPath), table: "InfoPlist", key: "CFBundleDisplayName"))
        // The name of an app is what the system shows for it, from its Info.plist in the
        // language asked for; the file name is only the last resort.
        let settingsURL = URL(fileURLWithPath: settingsPath)
        let settings = string(Source(location: .path(settingsPath), table: "InfoPlist", key: "CFBundleDisplayName"))
        return Names(
            language: language,
            systemSettings: settings ?? settingsURL.deletingPathExtension().lastPathComponent,
            privacyAndSecurity: pane,
            storage: string(Source(location: .path(storagePath), table: "InfoPlist", key: "CFBundleDisplayName")),
            lists: Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, string(source(of: $0))) })
        )
    }
}
