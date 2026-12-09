import ApplicationServices
import AppKit
import AVFoundation
import CoreGraphics

/// Whether the user lets the app have a permission.
nonisolated enum PermissionState: String, Sendable, Codable {
    case allowed
    case refused
    /// The user has not been asked yet. Only some permissions tell this apart from refused.
    case notDecided
}

/// A permission that the user grants the app in System Settings, Privacy & Security, and
/// what the app records with it. Each source that needs one asks whether it is granted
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

    /// How the activity log names the permission in a span that says it was missing.
    var identifier: String { rawValue }

    /// Whether the permission is needed only while Audio Capture is on.
    var isForSound: Bool { self == .microphone || self == .systemAudio }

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
        }
    }

    /// What the permission gives, said to the user in Settings.
    var purpose: String {
        switch self {
        case .screenRecording: "Records what is on the screen and the titles of windows, so you can see them on the timeline and search their text."
        case .accessibility: "Records what you type and click, the text of windows, what you select and the address of web pages."
        case .microphone: "Records the microphone while Audio Capture is on, so you can search what was said."
        case .systemAudio: "Records the sound the Mac plays while Audio Capture is on, so you can search what was said in calls and videos."
        }
    }

    /// The place in System Settings where the permission is given.
    var settingsURL: URL {
        let anchor = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .microphone: "Privacy_Microphone"
        case .systemAudio: "Privacy_AudioCapture"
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
            Task { _ = await Self.askForMicrophone() }
        case (.screenRecording, .refused):
            // The system shows its request only the first time it is asked.
            _ = CGRequestScreenCaptureAccess()
            NSWorkspace.shared.open(settingsURL)
        default:
            NSWorkspace.shared.open(settingsURL)
        }
    }

    /// Shows the system's request for the microphone when the user has not decided, and
    /// says what they decided.
    static func askForMicrophone() async -> PermissionState {
        guard microphone.state == .notDecided else { return microphone.state }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        return microphone.state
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
