import AppKit

/// A command's key within the app, as a menu item states it: a character and modifier keys.
/// It is matched by the character the key types in the keyboard layout in use, as AppKit
/// matches a menu's key equivalents, not by the key's place on the keyboard: ⌘F is the key
/// that types F, wherever a layout puts it.
struct KeyCommand: Equatable {
    /// The character, as `NSMenuItem.keyEquivalent` takes it: lower case for a letter.
    let character: String
    let modifiers: NSEvent.ModifierFlags

    init(_ character: String, _ modifiers: NSEvent.ModifierFlags) {
        self.character = character
        self.modifiers = modifiers.intersection([.command, .shift, .option, .control])
    }

    /// A global shortcut as a menu shows it beside its item.
    init(_ shortcut: Shortcut) {
        self.init(shortcut.menuKeyEquivalent, shortcut.modifiers)
    }

    static let closeOverlay = KeyCommand("\u{1B}", [])
    static let find = KeyCommand("f", [.command])
    static let copyImage = KeyCommand("c", [.shift, .command])
    static let getInfo = KeyCommand("i", [.command])
    static let toggleCinemaMode = KeyCommand("t", [.control, .option])
    static let undo = KeyCommand("z", [.command])
    static let redo = KeyCommand("z", [.shift, .command])
    static let zoomIn = KeyCommand("+", [.command])
    /// ⌘= zooms in as well, as in the system's apps: on many layouts "+" is Shift and "=".
    static let zoomInWithoutShift = KeyCommand("=", [.command])
    static let zoomOut = KeyCommand("-", [.command])

    /// Whether a key press is this command. A Shift that the layout needs to type a character
    /// without case, as "+" on a US keyboard, is part of the character, not a modifier.
    func matches(_ event: NSEvent) -> Bool {
        guard let typed = event.charactersIgnoringModifiers, !typed.isEmpty else { return false }
        var pressed = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let hasCase = typed.lowercased() != typed.uppercased()
        if !hasCase, !modifiers.contains(.shift) { pressed.remove(.shift) }
        return pressed == modifiers && typed.lowercased() == character
    }

    /// The combination as a menu shows it, for example "⇧⌘C".
    var displayString: String {
        var string = ""
        if modifiers.contains(.control) { string += "⌃" }
        if modifiers.contains(.option) { string += "⌥" }
        if modifiers.contains(.shift) { string += "⇧" }
        if modifiers.contains(.command) { string += "⌘" }
        return string + (character == "\u{1B}" ? "⎋" : character.uppercased())
    }

    /// The combination spelled out in words, as a sentence names it, for example
    /// "Control-Option-T": the modifier keys in the order a menu shows them, each by the name
    /// `name` gives it (macOS's own, `SystemString`), then the character, joined by `separator`,
    /// the language's mark between keys.
    func spelledOut(_ name: (SystemString) -> String, joinedBy separator: String) -> String {
        let keys: [(NSEvent.ModifierFlags, SystemString)] = [(.control, .controlKey), (.option, .optionKey), (.shift, .shiftKey), (.command, .commandKey)]
        return (keys.filter { modifiers.contains($0.0) }.map { name($0.1) } + [character.uppercased()]).joined(separator: separator)
    }

    /// The mark between the keys of a combination spelled out in words.
    static let separator = LocalizedStringResource("keys.separator", defaultValue: "-", comment: "The mark between the names of the keys of a key combination spelled out in a sentence, as in Control-Option-T. Write the mark your language puts between them, with any spaces it needs, such as “ + ”.")
}
