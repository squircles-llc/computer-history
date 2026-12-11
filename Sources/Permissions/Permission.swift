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
    /// The microphones, while Audio Capture is on.
    case microphone
    /// The sound the Mac plays, while Audio Capture is on.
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

    /// Whether the permission is needed only while Audio Capture is on.
    var isForSound: Bool { self == .microphone || self == .systemAudio }

    /// Whether the permission is for what the app reads of what the system keeps, not for
    /// what the app records itself. Without it the recording lacks nothing, so its absence
    /// is said in Settings only.
    var isForReading: Bool { self == .fullDiskAccess || self == .contacts }

    var state: PermissionState {
        switch self {
        case .screenRecording: CGPreflightScreenCaptureAccess() ? .allowed : .refused
        case .accessibility: AXIsProcessTrusted() ? .allowed : .refused
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .allowed
            case .notDetermined: .notDecided
            default: .refused
            }
        case .systemAudio: Self.systemAudioState()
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
        case .microphone: "Records the microphone while Audio Capture is on, so you can search what was said."
        case .systemAudio: "Records the sound the Mac plays while Audio Capture is on, so you can search what was said in calls and videos."
        case .fullDiskAccess: "Adds the activity that macOS reports from your devices: the apps you used on your other devices, what was playing, Focus, notifications, and who you messaged or called. Computer History reads only that activity, and never the text of a message."
        case .contacts: "Shows the people you messaged or called with the names and pictures in your contacts, and shows a person once for all the phone numbers and addresses their card lists."
        }
    }

    /// The place in System Settings where the permission is given.
    var settingsURL: URL {
        let anchor = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .microphone: "Privacy_Microphone"
        case .systemAudio: "Privacy_AudioCapture"
        case .fullDiskAccess: "Privacy_AllFiles"
        case .contacts: "Privacy_Contacts"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }

    /// Asks for a permission not given, or shows the list where it is given, to take it
    /// away. Asking puts the app in the list in System Settings. Where the system still
    /// shows a request of its own, that request is shown, which offers to open the list;
    /// otherwise the list is opened.
    @MainActor func request() {
        switch (self, state) {
        case (.accessibility, .refused):
            // The value of `kAXTrustedCheckOptionPrompt`, which Swift 6 does not let be read
            // as a global from here.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case (.microphone, .notDecided):
            Task { await Self.askForMicrophone() }
        case (.contacts, .notDecided):
            Task { await Self.askForContacts() }
        case (.screenRecording, .refused):
            // The system shows its request only the first time it is asked.
            _ = CGRequestScreenCaptureAccess()
            NSWorkspace.shared.open(settingsURL)
        default:
            NSWorkspace.shared.open(settingsURL)
        }
    }

    /// Shows the system's request for the microphone when the user has not decided.
    static func askForMicrophone() async {
        guard microphone.state == .notDecided else { return }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Shows the system's request for the user's contacts when the user has not decided.
    static func askForContacts() async {
        guard contacts.state == .notDecided else { return }
        _ = try? await CNContactStore().requestAccess(for: .contacts)
    }

    /// The permission to record what the Mac plays. The system has no public call that
    /// reads it without asking, so this asks the private one that System Settings is built
    /// on. Where that is not there, the permission is taken as not decided.
    private static func systemAudioState() -> PermissionState {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW),
              let symbol = dlsym(framework, "TCCAccessPreflight") else { return .notDecided }
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
        switch unsafeBitCast(symbol, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .allowed
        case 1: return .refused
        default: return .notDecided
        }
    }
}
