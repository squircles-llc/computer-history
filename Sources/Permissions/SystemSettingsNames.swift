import Foundation
import OSLog

/// The names that System Settings gives its lists, read from System Settings so that they
/// are the ones the user sees, in the user's language.
nonisolated enum SystemSettingsNames {
    private static let privacyExtension = Bundle(path: "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex")

    /// The name of a permission's list in Privacy & Security.
    static func privacyList(_ permission: Permission) -> String {
        let (key, fallback) = switch permission {
        case .screenRecording: ("SCREEN_CAPTURE_HEADER", "Screen & System Audio Recording")
        case .accessibility: ("ACCESSIBILITY", "Accessibility")
        case .microphone: ("MICROPHONE", "Microphone")
        case .systemAudio: ("AUDIO_CAPTURE_HEADER", "System Audio Recording Only")
        }
        // The key is returned when the table has no such string.
        guard let name = privacyExtension?.localizedString(forKey: key, value: nil, table: "Localizable"), name != key else {
            Logger(subsystem: "Permissions", category: "SystemSettingsNames")
                .error("System Settings has no name for \(key, privacy: .public); using \(fallback, privacy: .public)")
            return fallback
        }
        return name
    }
}
