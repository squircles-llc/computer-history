import OSLog

/// Open at Login, kept across a move to another Mac. The system keeps the login item for
/// each Mac, and Migration Assistant, a restore and an imported library do not carry it; the
/// app's settings do. So the settings keep the Mac on which the app last opened at login,
/// and at launch on another Mac the app turns the login item on again there. On the same
/// Mac the system's list stays the only truth: an item the user turned off in System
/// Settings stays off.
@MainActor enum OpenAtLogin {
    private static let logger = Logger(subsystem: "Settings", category: "OpenAtLogin")

    /// Turns the login item on or off for the user, and keeps the choice in the settings.
    static func set(_ isOn: Bool, preferences: Preferences, system: SettingsSystem) throws {
        defer { remember(preferences: preferences, system: system) }
        try system.setOpensAtLogin(isOn)
    }

    /// At launch: turns the login item on if it was on, on another Mac, and keeps what the
    /// system says now.
    static func carry(preferences: Preferences, system: SettingsSystem) {
        let mac = system.thisMac()
        if let chosen = preferences.opensAtLoginMac, chosen != mac, !system.opensAtLogin() {
            do {
                try system.setOpensAtLogin(true)
            } catch {
                // Kept as it is, so that the next launch tries again.
                logger.fault("Could not turn Open at Login on again on this Mac: \(error)")
                return
            }
        }
        remember(preferences: preferences, system: system)
    }

    private static func remember(preferences: Preferences, system: SettingsSystem) {
        preferences.opensAtLoginMac = system.opensAtLogin() ? system.thisMac() : nil
    }
}
