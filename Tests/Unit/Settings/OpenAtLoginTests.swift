import Foundation
import Testing
@testable import App

/// Open at Login after a move to another Mac: the settings carry it, the system's login item
/// does not.
@MainActor @Suite(.timeLimit(.minutes(1))) struct OpenAtLoginTests {
    /// A Mac whose login item is a switch the test can read, named `mac`.
    private final class LoginItems {
        var isOn: Bool
        var turnedOn = 0
        var fails = false
        init(isOn: Bool) { self.isOn = isOn }
    }

    private func system(_ items: LoginItems, mac: String) -> SettingsSystem {
        SettingsSystem(
            opensAtLogin: { items.isOn },
            setOpensAtLogin: { isOn in
                if items.fails { throw CocoaError(.featureUnsupported) }
                if isOn { items.turnedOn += 1 }
                items.isOn = isOn
            },
            thisMac: { mac }
        )
    }

    private func preferences() throws -> Preferences {
        Preferences(defaults: try #require(UserDefaults(suiteName: "OpenAtLoginTests-\(UUID().uuidString)")))
    }

    @Test func aMoveToAnotherMacTurnsItOnAgain() throws {
        let preferences = try preferences()
        let old = LoginItems(isOn: false)
        try OpenAtLogin.set(true, preferences: preferences, system: system(old, mac: "old"))
        #expect(preferences.opensAtLoginMac == "old")
        let new = LoginItems(isOn: false)
        OpenAtLogin.carry(preferences: preferences, system: system(new, mac: "new"))
        #expect(new.isOn)
        #expect(preferences.opensAtLoginMac == "new")
        // The next launch on the new Mac finds it on and does nothing more.
        OpenAtLogin.carry(preferences: preferences, system: system(new, mac: "new"))
        #expect(new.turnedOn == 1)
    }

    @Test func turnedOffInSystemSettingsOnTheSameMacStaysOff() throws {
        let preferences = try preferences()
        let items = LoginItems(isOn: false)
        try OpenAtLogin.set(true, preferences: preferences, system: system(items, mac: "mac"))
        items.isOn = false
        OpenAtLogin.carry(preferences: preferences, system: system(items, mac: "mac"))
        #expect(!items.isOn)
        #expect(preferences.opensAtLoginMac == nil)
        // Nor does a later move turn it on: the user's last choice was off.
        let new = LoginItems(isOn: false)
        OpenAtLogin.carry(preferences: preferences, system: system(new, mac: "new"))
        #expect(!new.isOn)
    }

    @Test func offOnTheOldMacStaysOffOnTheNew() throws {
        let preferences = try preferences()
        let old = LoginItems(isOn: true)
        try OpenAtLogin.set(false, preferences: preferences, system: system(old, mac: "old"))
        let new = LoginItems(isOn: false)
        OpenAtLogin.carry(preferences: preferences, system: system(new, mac: "new"))
        #expect(!new.isOn)
    }

    @Test func aFailureIsTriedAgainAtTheNextLaunch() throws {
        let preferences = try preferences()
        try OpenAtLogin.set(true, preferences: preferences, system: system(LoginItems(isOn: false), mac: "old"))
        let new = LoginItems(isOn: false)
        new.fails = true
        OpenAtLogin.carry(preferences: preferences, system: system(new, mac: "new"))
        #expect(preferences.opensAtLoginMac == "old")
        new.fails = false
        OpenAtLogin.carry(preferences: preferences, system: system(new, mac: "new"))
        #expect(new.isOn)
    }
}
