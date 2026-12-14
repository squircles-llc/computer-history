import AppKit
import OSLog
import Synchronization

/// Words the app shares with macOS, taken from the system's own bundles in the language the
/// app runs in, so that a button or a menu item reads as the system's does, and a feature of
/// macOS is named as macOS names it, in every language the system has. Each has the app's own
/// entry in the string catalog, which stands in where the system lacks the string or the
/// language.
///
/// Each string is named by where the system keeps it (bundle, table and key) and is taken
/// only where the system uses it in the same sense: a button that cancels, a menu command,
/// the name of a key, the name of a Focus. AppKit is asked first, as the framework whose
/// words the app's controls already use; its bundle is found by a public class, the others'
/// by their paths.
nonisolated enum SystemString: CaseIterable, Sendable {
    /// A button that closes a question and does nothing (AppKit, `Common`, `Cancel`).
    case cancel
    /// The button that accepts what an alert says (AppKit, `Common`, `OK`).
    case ok
    /// The menu command that opens an app's settings (AppKit, `MenuCommands`, `Settings…`).
    case settings
    /// A search field's placeholder and a button that searches (AppKit, `Common`, `Search`).
    case search
    /// The commands of the Edit menu and the Window menu, and the menus' titles (File, View, Window, Help) (AppKit, `MenuCommands`).
    case cut, copy, paste, delete, selectAll, minimize, bringAllToFront, closeWindow, file, view, window, help
    /// The title of the Services menu (AppKit, `Services`, `Services`).
    case services
    /// The labels of a calendar's buttons for the month before and after, as the system's date
    /// picker names them to VoiceOver (AppKit, `Accessibility`).
    case previousMonth, nextMonth
    /// Keys in shortcuts and on the keyboard (AppKit, `FunctionKeyNames`).
    case spaceKey, controlKey, optionKey, shiftKey, commandKey
    /// A button that puts a question off without answering it (AppKit, `Document`, `Not Now`).
    case notNow
    /// The alert of System Settings for a keyboard shortcut the system or another app already
    /// uses: its title and its message (`SpotlightPreferenceExtension.appex`, `Localizable`,
    /// `HOT_KEY_IN_USE_TITLE` and `HOT_KEY_IN_USE_MESSAGE`).
    case shortcutInUse, shortcutInUseBySystem
    /// The Dock's name (Dock, `InfoPlist`, `CFBundleDisplayName`).
    case dock
    /// A command that shows an item in the Finder (Dock, `DockMenus`, `SHOW_IN_FINDER`).
    case showInFinder
    /// What plays on the Mac, by the name of its module in Control Center (Control Center,
    /// `NowPlaying`, `Now Playing`), and Control Center's own name (`InfoPlist`,
    /// `CFBundleDisplayName`).
    case nowPlaying, controlCenter
    /// Low Power Mode, by the name of its row in Control Center (Control Center, `EnergyMode`,
    /// `Low Power Mode`).
    case lowPowerMode
    /// Where the Mac's power comes from, as System Settings, Battery, names it
    /// (`PowerPreferences.appex`, `BatteryUI`, `BATTERY_TITLE` and `POWER_ADAPTER_TITLE`).
    case battery, powerAdapter
    /// Focus, which silences notifications, by the name of its pane in System Settings
    /// (`FocusSettingsExtension.appex`, `InfoPlist`, `CFBundleDisplayName`).
    case focus
    /// The names of the Focus kinds macOS has, as Control Center and System Settings show them
    /// (`DoNotDisturb.framework`, `Localizable`, `MODE_NAME_…`).
    case doNotDisturbFocus, personalFocus, sleepFocus, workFocus, drivingFocus, fitnessFocus, readingFocus, gamingFocus, mindfulnessFocus, reduceInterruptionsFocus

    /// Where the system keeps a string.
    struct Source: Sendable, Equatable {
        /// A bundle of the system's.
        enum Location: Sendable, Equatable {
            /// AppKit, found by its public class `NSApplication`.
            case appKit
            /// A bundle with no public class, such as an extension of System Settings, by its path.
            case path(String)
        }

        let location: Location
        let table: String
        let key: String

        /// A string of AppKit's.
        static func appKit(_ table: String, _ key: String) -> Source { Source(location: .appKit, table: table, key: key) }

        /// A string of the bundle at `path`.
        static func path(_ path: String, _ table: String, _ key: String) -> Source { Source(location: .path(path), table: table, key: key) }

        /// The name of a kind of Focus.
        static func focusName(_ key: String) -> Source { .path("/System/Library/PrivateFrameworks/DoNotDisturb.framework", "Localizable", key) }

        var bundle: Bundle? {
            switch location {
            case .appKit: Bundle(for: NSApplication.self)
            case .path(let path): Bundle(path: path)
            }
        }

        /// Where it is, for the log and the documentation.
        var description: String {
            switch location {
            case .appKit: "AppKit, \(table), \(key)"
            case .path(let path): "\(path), \(table), \(key)"
            }
        }
    }

    var source: Source {
        switch self {
        case .cancel: .appKit("Common", "Cancel")
        case .ok: .appKit("Common", "OK")
        case .settings: .appKit("MenuCommands", "Settings\\U2026")
        case .search: .appKit("Common", "Search")
        case .cut: .appKit("MenuCommands", "Cut")
        case .copy: .appKit("MenuCommands", "Copy")
        case .paste: .appKit("MenuCommands", "Paste")
        case .delete: .appKit("MenuCommands", "Delete")
        case .selectAll: .appKit("MenuCommands", "Select All")
        case .minimize: .appKit("MenuCommands", "Minimize")
        case .bringAllToFront: .appKit("MenuCommands", "Bring All to Front")
        case .closeWindow: .appKit("MenuCommands", "Close Window")
        case .file: .appKit("MenuCommands", "File")
        case .view: .appKit("MenuCommands", "View")
        case .window: .appKit("MenuCommands", "Window")
        case .help: .appKit("MenuCommands", "Help")
        case .services: .appKit("Services", "Services")
        case .previousMonth: .appKit("Accessibility", "Previous Month")
        case .nextMonth: .appKit("Accessibility", "Next Month")
        case .spaceKey: .appKit("FunctionKeyNames", "Space")
        case .controlKey: .appKit("FunctionKeyNames", "Control")
        case .optionKey: .appKit("FunctionKeyNames", "Option")
        case .shiftKey: .appKit("FunctionKeyNames", "Shift")
        case .commandKey: .appKit("FunctionKeyNames", "Command")
        case .notNow: .appKit("Document", "Not Now")
        case .shortcutInUse: .path(Self.shortcutSettingsPath, "Localizable", "HOT_KEY_IN_USE_TITLE")
        case .shortcutInUseBySystem: .path(Self.shortcutSettingsPath, "Localizable", "HOT_KEY_IN_USE_MESSAGE")
        case .dock: .path(Self.dockPath, "InfoPlist", "CFBundleDisplayName")
        case .showInFinder: .path(Self.dockPath, "DockMenus", "SHOW_IN_FINDER")
        case .nowPlaying: .path(Self.controlCenterPath, "NowPlaying", "Now Playing")
        case .controlCenter: .path(Self.controlCenterPath, "InfoPlist", "CFBundleDisplayName")
        case .lowPowerMode: .path(Self.controlCenterPath, "EnergyMode", "Low Power Mode")
        case .battery: .path(Self.batteryPath, "BatteryUI", "BATTERY_TITLE")
        case .powerAdapter: .path(Self.batteryPath, "BatteryUI", "POWER_ADAPTER_TITLE")
        case .focus: .path("/System/Library/ExtensionKit/Extensions/FocusSettingsExtension.appex", "InfoPlist", "CFBundleDisplayName")
        case .doNotDisturbFocus: .focusName("MODE_NAME_DEFAULT")
        case .personalFocus: .focusName("MODE_NAME_PERSONAL")
        case .sleepFocus: .focusName("MODE_NAME_SLEEP")
        case .workFocus: .focusName("MODE_NAME_WORK")
        case .drivingFocus: .focusName("MODE_NAME_DRIVING")
        case .fitnessFocus: .focusName("MODE_NAME_FITNESS")
        case .readingFocus: .focusName("MODE_NAME_READING")
        case .gamingFocus: .focusName("MODE_NAME_GAMING")
        case .mindfulnessFocus: .focusName("MODE_NAME_MINDFULNESS")
        case .reduceInterruptionsFocus: .focusName("MODE_NAME_REDUCE_INTERRUPTIONS")
        }
    }

    static let dockPath = "/System/Library/CoreServices/Dock.app"
    static let shortcutSettingsPath = "/System/Library/ExtensionKit/Extensions/SpotlightPreferenceExtension.appex"
    static let finderPath = "/System/Library/CoreServices/Finder.app"
    static let controlCenterPath = "/System/Library/CoreServices/ControlCenter.app"
    static let batteryPath = "/System/Library/ExtensionKit/Extensions/PowerPreferences.appex"

    /// The Finder's advice for an item the user lacks permission for, with `^0` where the
    /// item's name goes (Finder, `LocalizableMerged`, `N30`): "You may be able to change your
    /// permission settings. Select “^0”, choose File > Get Info, and then check the Sharing &
    /// Permissions section." The app has no words of its own for it.
    static let finderPermissionAdvice = Source.path(finderPath, "LocalizableMerged", "N30")

    /// The name of a kind of Focus, by the kind macOS reports (`semanticType`); `nil` for a
    /// Focus the user made, whose name macOS does not report, and for a kind it has no name for.
    static func focus(ofKind kind: String) -> SystemString? {
        switch kind {
        case "Default": .doNotDisturbFocus
        case "PersonalTime": .personalFocus
        case "Sleep": .sleepFocus
        case "Work": .workFocus
        case "Driving": .drivingFocus
        case "Exercise": .fitnessFocus
        case "Reading": .readingFocus
        case "Gaming": .gamingFocus
        case "Mindfulness": .mindfulnessFocus
        case "ReduceInterruptions": .reduceInterruptionsFocus
        default: nil
        }
    }

    /// The app's own words, from its string catalog, in the language the app runs in.
    var fallback: String { String(localized: fallbackResource) }

    /// The app's own words in its string catalog. Where the system has the language, they
    /// are the system's words (`LocalizationTests`).
    var fallbackResource: LocalizedStringResource {
        switch self {
        case .cancel: LocalizedStringResource("Cancel", comment: "A button that closes a question and does nothing.")
        case .ok: LocalizedStringResource("OK", comment: "A button that accepts what an alert says.")
        case .settings: LocalizedStringResource("Settings…", comment: "A command that opens the app's settings.")
        case .search: LocalizedStringResource("Search", comment: "A search field's placeholder, and a button that searches.")
        case .cut: LocalizedStringResource("Cut", comment: "A command of the Edit menu.")
        case .copy: LocalizedStringResource("Copy", comment: "A command of the Edit menu.")
        case .paste: LocalizedStringResource("Paste", comment: "A command of the Edit menu.")
        case .delete: LocalizedStringResource("Delete", comment: "A command of the Edit menu.")
        case .selectAll: LocalizedStringResource("Select All", comment: "A command of the Edit menu.")
        case .minimize: LocalizedStringResource("Minimize", comment: "A command of the Window menu.")
        case .bringAllToFront: LocalizedStringResource("Bring All to Front", comment: "A command of the Window menu.")
        case .closeWindow: LocalizedStringResource("Close Window", comment: "A command of the File menu.")
        case .file: LocalizedStringResource("File", comment: "The title of the File menu.")
        case .view: LocalizedStringResource("menu.view", defaultValue: "View", comment: "The title of the View menu.")
        case .window: LocalizedStringResource("menu.window", defaultValue: "Window", comment: "The title of the Window menu.")
        case .help: LocalizedStringResource("Help", comment: "The title of the Help menu.")
        case .services: LocalizedStringResource("Services", comment: "The title of the Services menu, in the app's menu.")
        case .previousMonth: LocalizedStringResource("Previous Month", comment: "A button of the calendar that goes to the month before.")
        case .nextMonth: LocalizedStringResource("Next Month", comment: "A button of the calendar that goes to the month after.")
        case .spaceKey: LocalizedStringResource("Space", comment: "The space bar, as a keyboard shortcut names it, such as Control-Option-Space.")
        case .controlKey: LocalizedStringResource("Control", comment: "The name of the Control key on a Mac keyboard, shown on the keycap in the scroll gesture in Settings and in the alert of the shortcut recorder about the Option key. Use the name in AppKit’s FunctionKeyNames table.")
        case .optionKey: LocalizedStringResource("Option", comment: "The name of the Option key on a Mac keyboard, shown on the keycap in the scroll gesture in Settings and in the alert of the shortcut recorder about the Option key. Use the name in AppKit’s FunctionKeyNames table.")
        case .shiftKey: LocalizedStringResource("Shift", comment: "The name of the Shift key on a Mac keyboard, in a key combination spelled out in words, such as Shift-Command-C. Use the name in AppKit’s FunctionKeyNames table.")
        case .commandKey: LocalizedStringResource("Command", comment: "The name of the Command key on a Mac keyboard, in the alert of the shortcut recorder about the Option key and in a key combination spelled out in words. Use the name in AppKit’s FunctionKeyNames table.")
        case .notNow: LocalizedStringResource("Not Now", comment: "A button that puts a question off without answering it.")
        case .shortcutInUse: LocalizedStringResource("Keyboard Shortcut in Use", comment: "The title of the alert shown when the keys pressed to record a keyboard shortcut are already in use. System Settings’ own title for it.")
        case .shortcutInUseBySystem: LocalizedStringResource("This keyboard shortcut is already in use by the system or another application. Please choose another shortcut or use Keyboard settings to customize other system shortcuts.", comment: "The message of the alert shown when the keys pressed to record a keyboard shortcut are already a shortcut of macOS. System Settings’ own message for it. Keyboard settings are in System Settings.")
        case .dock: LocalizedStringResource("Dock", comment: "The name of the Dock, as the Finder shows it.")
        case .showInFinder: LocalizedStringResource("Show in Finder", comment: "A button that shows an item in the Finder, such as the library's folder.")
        case .nowPlaying: LocalizedStringResource("Now Playing", comment: "What plays on the Mac, by the name of its module in Control Center: the name of the Now Playing pane of Settings and of the source in the app’s menu, why a search result was found, and what VoiceOver says before what played in a moment’s info.")
        case .controlCenter: LocalizedStringResource("Control Center", comment: "The name of Control Center, as the Finder shows it.")
        case .lowPowerMode: LocalizedStringResource("Low Power Mode", comment: "A state of the Mac in a moment's info: Low Power Mode was on, by the name of its row in Control Center.")
        case .battery: LocalizedStringResource("Battery", comment: "In a moment's details, beside Power: the Mac ran on its battery, as System Settings, Battery, names it.")
        case .powerAdapter: LocalizedStringResource("Power Adapter", comment: "In a moment's details, beside Power: the Mac ran on its power adapter, as System Settings, Battery, names it.")
        case .focus: LocalizedStringResource("Focus", comment: "The name of Focus, the feature of macOS that silences notifications, as System Settings names its pane. A kind of activity macOS reports that could not be read for a stretch. Use the name of the pane in System Settings.")
        case .doNotDisturbFocus: LocalizedStringResource("focus.doNotDisturb", defaultValue: "Do Not Disturb", comment: "The name of the Focus Do Not Disturb, as Control Center shows it.")
        case .personalFocus: LocalizedStringResource("focus.personal", defaultValue: "Personal", comment: "The name of the Focus Personal, as Control Center shows it.")
        case .sleepFocus: LocalizedStringResource("focus.sleep", defaultValue: "Sleep", comment: "The name of the Focus Sleep, as Control Center shows it.")
        case .workFocus: LocalizedStringResource("focus.work", defaultValue: "Work", comment: "The name of the Focus Work, as Control Center shows it.")
        case .drivingFocus: LocalizedStringResource("focus.driving", defaultValue: "Driving", comment: "The name of the Focus Driving, as Control Center shows it.")
        case .fitnessFocus: LocalizedStringResource("focus.fitness", defaultValue: "Fitness", comment: "The name of the Focus Fitness, as Control Center shows it.")
        case .readingFocus: LocalizedStringResource("focus.reading", defaultValue: "Reading", comment: "The name of the Focus Reading, as Control Center shows it.")
        case .gamingFocus: LocalizedStringResource("focus.gaming", defaultValue: "Gaming", comment: "The name of the Focus Gaming, as Control Center shows it.")
        case .mindfulnessFocus: LocalizedStringResource("focus.mindfulness", defaultValue: "Mindfulness", comment: "The name of the Focus Mindfulness, as Control Center shows it.")
        case .reduceInterruptionsFocus: LocalizedStringResource("focus.reduceInterruptions", defaultValue: "Reduce Interruptions", comment: "The name of the Focus Reduce Interruptions, as Control Center shows it.")
        }
    }

    /// The string in the language the app runs in: the system's, or the app's own where the
    /// system has none in that language. A string the system lacks in every language (a key
    /// renamed or removed in another version of macOS) is a fault in the log, once.
    var text: String {
        if let value = Self.lookUp(source) { return value }
        Self.noteIfMissing(source)
        return fallback
    }

    private static let log = Logger(subsystem: "llc.squircles.computer-history", category: "SystemString")
    private static let noted = Mutex<Set<String>>([])

    /// Logs a fault, once for each source, when the system has the string in no language:
    /// its bundle, table or key is gone. A language the system lacks is not a fault.
    static func noteIfMissing(_ source: Source) {
        guard !isPresent(source), noted.withLock({ $0.insert(source.description).inserted }) else { return }
        log.fault("The system has no string at \(source.description, privacy: .public)")
    }

    /// Whether the system has the string in the bundle's development language.
    static func isPresent(_ source: Source) -> Bool {
        guard let bundle = source.bundle else { return false }
        return string(source, in: bundle, localization: bundle.developmentLocalization ?? "en") != nil
    }

    /// The language the app's interface is in: the first of the user's languages that the
    /// app has words for.
    static var appLanguage: String { Bundle.main.preferredLocalizations.first ?? "en" }

    /// A string of the system's in `language`, or `nil` when the bundle, the table or the key
    /// is missing, or when the bundle has no localization of that language and script. A
    /// bundle falls back to its own development language for a language it lacks; that is
    /// not a translation, so it is refused here.
    static func lookUp(_ source: Source, language: String = appLanguage) -> String? {
        guard let bundle = source.bundle,
              let localization = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: [language]).first,
              isSameLanguage(localization, language) else { return nil }
        return string(source, in: bundle, localization: localization)
    }

    /// The string of `bundle`'s localization `localization`, or `nil` when its table has no
    /// such string. A bundle's `InfoPlist` table may leave out the bundle's development
    /// language (System Settings' tables have no English), whose words are then the
    /// Info.plist's own.
    static func string(_ source: Source, in bundle: Bundle, localization: String) -> String? {
        // A bundle gives back the key, or the value given, when its table has no such string;
        // a value no string has tells that apart from a translation equal to its key.
        let absent = "\u{0}"
        let value = bundle.localizedString(forKey: source.key, value: absent, table: source.table, localizations: [Locale.Language(identifier: localization)])
        if value != absent, !value.isEmpty { return value }
        guard source.table == "InfoPlist", isSameLanguage(localization, bundle.developmentLocalization ?? "en"),
              let own = bundle.infoDictionary?[source.key] as? String, !own.isEmpty else { return nil }
        return own
    }

    /// Whether a bundle's localization is in the language asked for, in the same script:
    /// French of Canada stands for French and `no` for `nb`, but English does not stand for Serbian, nor
    /// Traditional Chinese for Simplified.
    static func isSameLanguage(_ localization: String, _ language: String) -> Bool {
        let found = Locale.Language(identifier: Locale.Language(identifier: localization).maximalIdentifier)
        let asked = Locale.Language(identifier: Locale.Language(identifier: language).maximalIdentifier)
        return code(found) == code(asked) && found.script == asked.script
    }

    /// The language's code, with the macrolanguage Norwegian (`no`) as Bokmål (`nb`), which
    /// the system's bundles name `no`.
    private static func code(_ language: Locale.Language) -> String? {
        let code = language.languageCode?.identifier
        return code == "no" ? "nb" : code
    }
}
