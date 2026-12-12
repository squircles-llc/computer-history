import AppKit
import Carbon.HIToolbox
import KeyboardShortcuts

/// A shortcut that works in every app: KeyboardShortcuts records, stores and registers it,
/// and warns when a menu item or the system already uses the keys.
enum GlobalShortcut: CaseIterable {
    case timeline
    case marker

    var name: KeyboardShortcuts.Name {
        switch self {
        case .timeline: .toggleTimeline
        case .marker: .toggleMarker
        }
    }

    /// The keys now, to show in a menu; `nil` while the user has cleared them.
    var shortcut: Shortcut? { KeyboardShortcuts.getShortcut(for: name).map(Shortcut.init) }

    /// Moves shortcuts stored by earlier builds, as "key code:modifier flags" under the app's
    /// own names (an empty text where cleared), into the store that registers them. The
    /// marker's former default, ⌃⌥S, is not moved, so that it becomes the present one.
    static func migrate(from defaults: UserDefaults, store: @MainActor (KeyboardShortcuts.Shortcut?, KeyboardShortcuts.Name) -> Void = KeyboardShortcuts.setShortcut) {
        for (key, shortcut) in [("timelineShortcut", Self.timeline), ("markerShortcut", .marker), ("starShortcut", .marker)] {
            guard let stored = defaults.string(forKey: key) else { continue }
            defaults.removeObject(forKey: key)
            let parts = stored.split(separator: ":").compactMap { UInt($0) }
            let formerMarkerDefault = [UInt(kVK_ANSI_S), NSEvent.ModifierFlags([.control, .option]).rawValue]
            if shortcut == .marker, parts == formerMarkerDefault { continue }
            let keys = parts.count == 2 ? KeyboardShortcuts.Shortcut(KeyboardShortcuts.Key(rawValue: Int(parts[0])), modifiers: NSEvent.ModifierFlags(rawValue: parts[1])) : nil
            store(keys, shortcut.name)
        }
    }
}

extension KeyboardShortcuts.Name {
    // Not ⇧⌘Space and ⇧⌘S: the system reserves ⇧⌘Space for Siri.
    static let toggleTimeline = Self("toggleTimeline", initial: .init(.space, modifiers: [.control, .option]))
    static let toggleMarker = Self("toggleMarker", initial: .init(.m, modifiers: [.control, .option]))
}

extension Shortcut {
    init(_ shortcut: KeyboardShortcuts.Shortcut) {
        self.init(keyCode: UInt32(shortcut.carbonKeyCode), modifiers: shortcut.modifiers)
    }
}
