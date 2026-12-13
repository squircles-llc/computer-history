import AppKit
import Carbon.HIToolbox
import Testing
@testable import App

/// The global shortcuts: what earlier builds stored, and the row that records them.
@MainActor @Suite(.timeLimit(.minutes(1))) struct GlobalShortcutTests {
    private func defaults() throws -> (UserDefaults, String) {
        let suite = "GlobalShortcutTests-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    /// A chosen shortcut and a cleared one move to the store that registers them, under the
    /// app's present and former names; the marker's former default ⌃⌥S is left to become ⌃⌥M.
    @Test func shortcutsStoredByEarlierBuildsMove() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let controlOption = NSEvent.ModifierFlags([.control, .option]).rawValue
        defaults.set("\(kVK_ANSI_T):\(NSEvent.ModifierFlags([.command, .shift]).rawValue)", forKey: "timelineShortcut")
        defaults.set("", forKey: "starShortcut")
        var stored: [(KeyboardShortcuts.Shortcut?, KeyboardShortcuts.Name)] = []
        GlobalShortcut.migrate(from: defaults) { stored.append(($0, $1)) }
        #expect(stored.count == 2)
        #expect(stored.first?.1 == .toggleTimeline && stored.first?.0 == KeyboardShortcuts.Shortcut(.t, modifiers: [.command, .shift]))
        #expect(stored.last?.1 == .toggleMarker && stored.last?.0 == nil)
        #expect(defaults.object(forKey: "timelineShortcut") == nil && defaults.object(forKey: "starShortcut") == nil)

        stored = []
        defaults.set("\(kVK_ANSI_S):\(controlOption)", forKey: "markerShortcut")
        GlobalShortcut.migrate(from: defaults) { stored.append(($0, $1)) }
        #expect(stored.isEmpty && defaults.object(forKey: "markerShortcut") == nil)
    }

    /// The defaults are ⌃⌥Space and ⌃⌥M.
    @Test func theDefaultsAreControlOptionSpaceAndM() {
        #expect(KeyboardShortcuts.Name.toggleTimeline.initialShortcut == KeyboardShortcuts.Shortcut(.space, modifiers: [.control, .option]))
        #expect(KeyboardShortcuts.Name.toggleMarker.initialShortcut == KeyboardShortcuts.Shortcut(.m, modifiers: [.control, .option]))
        #expect(Shortcut(KeyboardShortcuts.Shortcut(.m, modifiers: [.control, .option])).displayString == "⌃⌥M")
    }

    /// The row has the recorder and, after it, the symbol button that restores the default:
    /// the system's bordered button, round, filled and as tall as the recorder, dimmed while
    /// the shortcut is the default; restoring tells what shows the shortcut.
    @Test func theRowRestoresTheDefault() throws {
        let name = KeyboardShortcuts.Name("test-\(UUID().uuidString)", initial: .init(.k, modifiers: [.control, .option]))
        defer { UserDefaults.standard.removeObject(forKey: "KeyboardShortcuts_\(name.rawValue)") }
        var changes = 0
        let row = SettingsRowView(row: SettingsPage.Row("shortcuts.test", "Test", control: .shortcut(name, changed: { changes += 1 })))
        let recorder = try #require(row.recorder), restore = try #require(row.restore)
        #expect(row.controls?.arrangedSubviews.filter { !$0.isHidden } == [recorder, restore])
        #expect(restore.title.isEmpty, "\(restore.title)")
        #expect(restore.toolTip == "Restore Default" && restore.image != nil)
        #expect(!restore.isEnabled)
        #expect(restore.bezelStyle == .push && restore.borderShape == .circle && restore.isBordered)
        row.layoutSubtreeIfNeeded()
        #expect(restore.frame.height == recorder.frame.height && restore.frame.width == restore.frame.height, "\(restore.frame) \(recorder.frame)")

        KeyboardShortcuts.setShortcut(.init(.j, modifiers: [.command, .option]), for: name)
        row.refresh()
        #expect(restore.isEnabled)
        restore.performClick(nil)
        #expect(KeyboardShortcuts.getShortcut(for: name) == name.initialShortcut && !restore.isEnabled && changes == 1)
    }
}
