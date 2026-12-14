import ApplicationServices
import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import UserNotifications

/// Whether the user lets the app have a permission.
nonisolated enum PermissionState: String, Sendable, Codable {
    /// No answer has arrived from the permission service yet.
    case unknown
    case allowed
    /// Allowed, but the user gets less of it than the app asks for: notifications that are
    /// delivered and not shown on the desktop.
    case limited
    case refused
    /// The user has not been asked yet. Only some permissions tell this apart from refused.
    case notDecided

    /// Whether the app may use the permission, fully or not.
    var isGranted: Bool { self == .allowed || self == .limited }
}

/// A permission that the user grants the app in System Settings, Privacy & Security, and
/// what the app records or reads with it. Each source that needs one asks whether it is granted
/// before it reads, and records nothing without it; the rest of the app keeps working.
nonisolated enum Permission: String, CaseIterable, Sendable {
    /// The picture of the screen, and with it the frames, their text and the timeline, and
    /// the titles of windows.
    case screenRecording = "screen"
    /// Keys, typed text, the element under a click, the text of windows, what is
    /// selected, and the address of the page in a browser.
    case accessibility
    /// The microphones, while Audio is on.
    case microphone
    /// The sound the Mac plays, while Audio is on.
    case systemAudio = "systemSound"
    /// What the system itself recorded of the user's devices, in its Biome store: the apps
    /// in front on the other devices, what played, the Focus, notifications, and who was
    /// written to or called. The store is in a folder that the system opens only to an app
    /// with Full Disk Access.
    case fullDiskAccess
    /// The user's contacts, read when people are shown: the name and picture of the card
    /// that holds a phone number, address or profile someone wrote or called from, and
    /// which of those handles are one person's.
    case contacts
    /// The notifications the app sends, such as the reminder that recording is paused.
    case notifications

    /// How the activity log names the permission in a span that says it was missing.
    var identifier: String { rawValue }

    /// Whether the permission is needed only while Audio is on.
    var isForSound: Bool { self == .microphone || self == .systemAudio }

    /// Whether the app records something with the permission. The others are for what the
    /// app reads of what the system keeps and for what it tells the user: without one of
    /// them the recording lacks nothing, so its absence is said in Settings only.
    var isForRecording: Bool {
        switch self {
        case .screenRecording, .accessibility, .microphone, .systemAudio: true
        case .fullDiskAccess, .contacts, .notifications: false
        }
    }

    /// Whether the user lets the app have the permission, as the system says now. Where the
    /// public call says only whether it is given, the permission service tells a permission
    /// never asked about from one turned off; it is asked only when the permission is not
    /// given, since that is the only case where the two differ.
    @concurrent func readState() async -> PermissionState {
        // A stalled system call must not queue every other permission behind it.
        let executor = QueueTaskExecutor(label: "Permissions.\(identifier)")
        return await withTaskExecutorPreference(executor) { await preflight() }
    }

    /// Whether the system lets this process use the Accessibility API now. It asks the user
    /// for nothing.
    static var isAccessibilityAllowed: Bool { AXIsProcessTrusted() }

    private func preflight() async -> PermissionState {
        switch self {
        case .screenRecording: CGPreflightScreenCaptureAccess() ? .allowed : PermissionService.preflight(self) == .notDecided ? .notDecided : .refused
        case .accessibility: AXIsProcessTrusted() ? .allowed : PermissionService.preflight(self) == .notDecided ? .notDecided : .refused
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .allowed
            case .notDetermined: .notDecided
            default: .refused
            }
        // No public call reports it. Without the service it is taken as not decided: the
        // tap that records the Mac's sound shows the system's request when it starts.
        case .systemAudio: PermissionService.preflight(self) ?? .notDecided
        case .fullDiskAccess: BiomeStore.real.access
        case .contacts:
            // macOS has no access to only some contacts: the app reads every card or none.
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized: .allowed
            case .notDetermined: .notDecided
            default: .refused
            }
        case .notifications:
            await withCheckedContinuation { answer in
                UNUserNotificationCenter.current().getNotificationSettings { settings in
                    answer.resume(returning: Self.notificationState(authorization: settings.authorizationStatus, alertStyle: settings.alertStyle))
                }
            }
        }
    }

    /// What the user lets the app have of notifications. Allowed without an alert style,
    /// or only on trial, they are delivered to Notification Center and not shown on the
    /// desktop as they arrive.
    static func notificationState(authorization: UNAuthorizationStatus, alertStyle: UNAlertStyle) -> PermissionState {
        switch authorization {
        case .notDetermined: .notDecided
        case .authorized: alertStyle == .none ? .limited : .allowed
        case .provisional: .limited
        default: .refused
        }
    }

    /// The list in System Settings, Privacy & Security, where the permission is given, by
    /// the name System Settings itself shows; `nil` when it has none.
    var settingsName: String? {
        SystemSettingsNames.privacyList(self)
    }

    /// Where the user gives the permission, by the most exact name System Settings has:
    /// the list, else the pane the list is in, else System Settings. Notifications is a
    /// pane of its own.
    var settingsPlace: String {
        settingsName ?? (self == .notifications ? nil : SystemSettingsNames.privacyAndSecurity) ?? SystemSettingsNames.systemSettings
    }

    /// The command that leads to where the permission is given: "Allow Screen Recording…", or
    /// "Open" and the place where the permission has no name of its own.
    var allowTitle: String {
        settingsName.map { String(localized: "Allow \($0)…", comment: "A command that opens where a permission the app lacks is given: a button of the timeline while the screen is not being recorded, which opens the permission's row in Settings, and the button on Audio in the app's menu while one of its two permissions is missing, which asks for it. The placeholder is the permission's name in System Settings, such as Screen Recording or Microphone.") }
            ?? String(localized: "Open \(settingsPlace)…", comment: "A command that opens a place in System Settings: where a permission is given, or Storage while the disk is full; in the app’s menu, an alert, the timeline or Settings. The placeholder is the name of that place in System Settings.")
    }

    /// What the app cannot do without the permission, said to the user; for the screen, the
    /// missing permission itself, which the Allow… beside it answers.
    var consequence: String {
        switch self {
        // The permission, not its effect: the Allow… beside it then follows from the words.
        case .screenRecording: String(localized: "\(LocalizedText.appName) doesn’t have permission to record the screen.", comment: "What the app is missing while the Screen Recording permission is refused: on the timeline before the Allow… button, and in the help tag of its icon in the menu bar. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
        case .accessibility: String(localized: "Typed text, clicks, window text and web addresses are not being recorded.", comment: "What the app cannot do without the Accessibility permission.")
        case .microphone: String(localized: "The microphone is not being recorded.", comment: "What the app cannot do without the Microphone permission.")
        case .systemAudio: String(localized: "The sound the Mac plays is not being recorded.", comment: "What the app cannot do without the System Audio Recording permission.")
        case .fullDiskAccess: String(localized: "Activity that macOS reports from your devices is not being added.", comment: "What the app cannot do without the Full Disk Access permission.")
        case .contacts: String(localized: "People are shown by what each message or call named, not by your contacts.", comment: "What the app cannot do without the Contacts permission.")
        case .notifications: String(localized: "\(LocalizedText.appName) cannot send you notifications.", comment: "What the app cannot do without the Notifications permission. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
        }
    }

    /// What the permission gives, said to the user in Settings: one sentence, of one voice.
    var purpose: String {
        switch self {
        case .screenRecording: String(localized: "Records what is on the screen and the titles of windows.", comment: "In Settings, what the Screen Recording permission gives the app.")
        case .accessibility: String(localized: "Records what you type, click and select, the text of windows and the addresses of web pages.", comment: "In Settings, what the Accessibility permission gives the app.")
        case .microphone: String(localized: "Records what the microphone hears while audio recording is on.", comment: "In Settings, what the Microphone permission gives the app. Audio recording is the app’s feature that records sound, turned on in Settings and in the app’s menu in the menu bar.")
        // The tap of Core Audio needs this permission of its own, whatever the app may do
        // with the screen: macOS keeps a list for apps that record sound without it.
        case .systemAudio: String(localized: "Records the sound your Mac plays while audio recording is on.", comment: "In Settings, what the System Audio Recording permission gives the app. Audio recording is the app’s feature that records sound, turned on in Settings and in the app’s menu in the menu bar.")
        case .fullDiskAccess: String(localized: "Adds the activity macOS reports from your other devices, without the text of messages.", comment: "In Settings, what the Full Disk Access permission gives the app: the activity macOS reports from the user’s other devices, which the app imports without the text of any message.")
        case .contacts: String(localized: "Shows the people you messaged or called with the names and pictures in your contacts.", comment: "In Settings, what the Contacts permission gives the app.")
        case .notifications: String(localized: "Sends the pause reminder and suggestions to record audio.", comment: "In Settings, what the Notifications permission gives the app: the pause reminder, and the offer to record audio.")
        }
    }

    /// What a permission's row says beside what it is for, in a state where it is given
    /// but works only in part: notifications allowed without being shown on the desktop.
    func advice(in state: PermissionState) -> String? {
        guard self == .notifications, state == .limited else { return nil }
        return String(localized: "Notifications aren’t shown on the desktop.", comment: "In Settings: after the sentence that says what the app’s notifications are for, when they are allowed but not shown on the desktop as they arrive.")
    }

    /// How the user gives Full Disk Access: the system has no request for it, so the app is
    /// not in a list until the user adds it. The steps are those of the page `settingsURL`
    /// opens: a list of apps that says of each what it may read, with an Add button under it.
    /// Said by the alert that Allow… shows before it opens the page.
    static var fullDiskAccessSteps: String {
        let place = Permission.fullDiskAccess.settingsPlace
        guard let list = SystemSettingsNames.filesAndFolders else {
            return String(localized: "Click the Add button (+) below the list, choose \(LocalizedText.appName), then turn on \(place).", comment: "The text of the alert shown before System Settings opens where Full Disk Access is given: how to give it. The first placeholder is the app’s name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder. The second is the permission’s name in System Settings, such as Full Disk Access.")
        }
        return String(localized: "In \(list), click the Add button (+) below the list, choose \(LocalizedText.appName), then turn on \(place).", comment: "The text of the alert shown before System Settings opens where Full Disk Access is given: how to give it. The first placeholder is the name of the list in System Settings, such as Files & Folders. The second is the app’s name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder. The third is the permission’s name there, such as Full Disk Access.")
    }

    /// The list in System Settings where the permission is given, by the anchor System
    /// Settings' own shortcuts open it with. On macOS 27.3 each opens its list. Full Disk
    /// Access is given in Files & Folders, the list of apps with what each may read: its own
    /// anchor (`Privacy_AllFiles`) only scrolls Privacy & Security to a row. The System
    /// Audio Recording permission is a part of the Screen & System Audio Recording list.
    /// Notifications are allowed on the app's own page in Notifications, which opens by the
    /// app's bundle identifier.
    var settingsURL: URL {
        func list(_ anchor: String) -> String { "com.apple.settings.PrivacySecurity.extension?\(anchor)" }
        let page = switch self {
        case .screenRecording: list("Privacy_ScreenCapture")
        case .accessibility: list("Privacy_Accessibility")
        case .microphone: list("Privacy_Microphone")
        case .systemAudio: list("Privacy_AudioCapture")
        case .fullDiskAccess: list("Privacy_FilesAndFolders")
        case .contacts: list("Privacy_Contacts")
        case .notifications: "com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")"
        }
        return URL(string: "x-apple.systempreferences:\(page)")!
    }

    /// A step of what allowing a permission does.
    enum Step: Equatable {
        /// The system's request: Allow and Don't Allow, or a button that opens the list.
        case ask
        /// The list in System Settings where the permission is given, with the app in it.
        case openSettings
    }

    /// What allowing the permission does in a state, so that it always shows the user
    /// something. While the user has not decided, the system shows its request, which also
    /// puts the app in the list; once the user decided, the system asks no more, and the
    /// list is opened, where the app already is. Full Disk Access has no request: the user
    /// adds the app to the list in Files & Folders. Accessibility's request is not shown on macOS 27.3 (the
    /// system logs that it chose not to show it, and puts the app in no list), so the list
    /// is opened as well.
    func steps(in state: PermissionState) -> [Step] {
        guard state != .unknown else { return [] }
        guard state == .notDecided, self != .fullDiskAccess else { return [.openSettings] }
        return self == .accessibility ? [.ask, .openSettings] : [.ask]
    }

    /// Shows the system's request for the permission, if the user has not decided.
    /// Returns once the request is answered where the system says when; the requests of the
    /// screen and of Accessibility are shown without waiting.
    func ask() async {
        switch self {
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .accessibility:
            // The value of `kAXTrustedCheckOptionPrompt`, which Swift 6 does not let be read
            // as a global from here.
            var options: [CFString: Any] = ["AXTrustedCheckOptionPrompt" as CFString: true]
            // From macOS 27.3 an app asks to control every app, or the apps it names.
            if #available(macOS 27.3, *) {
                options[kAXTrustedCheckOptionTargetBundleIdentifier] = kAXTrustedCheckTargetAllApplications
            }
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        case .microphone:
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .systemAudio:
            await PermissionService.request(self)
        case .contacts:
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        case .notifications:
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        case .fullDiskAccess:
            break
        }
    }
}
