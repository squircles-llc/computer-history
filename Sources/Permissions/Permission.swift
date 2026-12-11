import ApplicationServices
import AppKit
import AVFoundation
import Contacts
import CoreGraphics

/// Whether the user lets the app have a permission.
nonisolated enum PermissionState: String, Sendable, Codable {
    case allowed
    case refused
    /// The user has not been asked yet. Only some permissions tell this apart from refused.
    case notDecided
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

    /// How the activity log names the permission in a span that says it was missing.
    var identifier: String { rawValue }

    /// Whether the permission is needed only while Audio is on.
    var isForSound: Bool { self == .microphone || self == .systemAudio }

    /// Whether the permission is for what the app reads of what the system keeps, not for
    /// what the app records itself. Without it the recording lacks nothing, so its absence
    /// is said in Settings only.
    var isForReading: Bool { self == .fullDiskAccess || self == .contacts }

    /// Whether the user lets the app have the permission, as the system says now. Where the
    /// public call says only whether it is given, the permission service tells a permission
    /// never asked about from one turned off; it is asked only when the permission is not
    /// given, since that is the only case where the two differ.
    var state: PermissionState {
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
            switch CNContactStore.authorizationStatus(for: .contacts) {
            // The cards the user chose are the ones the app may read.
            case .authorized, .limited: .allowed
            case .notDetermined: .notDecided
            default: .refused
            }
        }
    }

    var isGranted: Bool { state == .allowed }

    /// The list in System Settings, Privacy & Security, where the permission is given, by
    /// the name System Settings itself shows; `nil` when it has none.
    var settingsName: String? {
        SystemSettingsNames.privacyList(self)
    }

    /// Where the user gives the permission, by the most exact name System Settings has:
    /// the list, else the pane, else System Settings.
    var settingsPlace: String {
        settingsName ?? SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings
    }

    /// What the app cannot record without the permission, said to the user.
    var consequence: String {
        switch self {
        case .screenRecording: "The screen and window titles are not being recorded."
        case .accessibility: "Typed text, clicks, window text and web addresses are not being recorded."
        case .microphone: "The microphone is not being recorded."
        case .systemAudio: "The sound the Mac plays is not being recorded."
        case .fullDiskAccess: "Activity that macOS reports from your devices is not being added."
        case .contacts: "People are shown by what each message or call named, not by your contacts."
        }
    }

    /// What the permission gives, said to the user in Settings.
    var purpose: String {
        switch self {
        case .screenRecording: "Records what is on the screen and the titles of windows, so you can see them on the timeline and search their text."
        case .accessibility: "Records what you type and click, the text of windows, what you select and the address of web pages."
        case .microphone: "Records the microphone while Audio is on, so you can search what was said."
        case .systemAudio:
            // The tap of Core Audio needs this permission of its own. Sound recorded with the
            // screen comes only through a screen stream, which macOS treats as sharing the
            // screen ("Lessons.md", "An open screen stream silences notifications").
            "Records the sound the Mac plays while Audio is on, so you can search what was said in calls and videos. "
                + "It is asked for apart from \(Self.screenRecording.settingsPlace) because Computer History records the sound on its own: "
                + "recording it with the screen would make macOS treat the screen as shared and silence notifications."
        case .fullDiskAccess: "Adds the activity that macOS reports from your devices: the apps you used on your other devices, what was playing, Focus, notifications, and who you messaged or called. Computer History reads only that activity, and never the text of a message."
        case .contacts: "Shows the people you messaged or called with the names and pictures in your contacts, and shows a person once for all the phone numbers and addresses their card lists."
        }
    }

    /// What the user does in System Settings to allow the permission, where the system does
    /// not put the app in the list. Full Disk Access has no request, so the app is not in its
    /// list until the user adds it; and on macOS 27.3 its anchor opens Privacy & Security on
    /// the list's row, not the list.
    var howToAllow: String? {
        guard self == .fullDiskAccess else { return nil }
        let pane = SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings
        return "To allow it, click \(settingsPlace) in \(pane), click the Add button (+), then choose Computer History."
    }

    /// The list in System Settings where the permission is given, by the anchor System
    /// Settings' own shortcuts open it with. On macOS 27.3 each opens its list, but Full
    /// Disk Access's only scrolls Privacy & Security to the list's row; the System Audio
    /// Recording permission is a part of the Screen & System Audio Recording list.
    var settingsURL: URL {
        let anchor = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .microphone: "Privacy_Microphone"
        case .systemAudio: "Privacy_AudioCapture"
        case .fullDiskAccess: "Privacy_AllFiles"
        case .contacts: "Privacy_Contacts"
        }
        return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)")!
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
    /// adds the app to its list. Accessibility's request is not shown on macOS 27.3 (the
    /// system logs that it chose not to show it, and puts the app in no list), so the list
    /// is opened as well.
    func steps(in state: PermissionState) -> [Step] {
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
        case .fullDiskAccess:
            break
        }
    }
}
