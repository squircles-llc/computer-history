import AppKit
import Carbon.HIToolbox

/// A key combination, such as ⌃⌥Space.
struct Shortcut: Equatable {
    var keyCode: UInt32
    var modifiers: NSEvent.ModifierFlags

    // Not the original's ⇧⌘Space and ⇧⌘S: the system now reserves ⇧⌘Space for Siri, and
    // the original, when it runs, still registers both.
    static let defaultTimeline = Shortcut(keyCode: UInt32(kVK_Space), modifiers: [.control, .option])
    static let defaultMarker = Shortcut(keyCode: UInt32(kVK_ANSI_S), modifiers: [.control, .option])
    static let closeOverlay = Shortcut(keyCode: UInt32(kVK_Escape), modifiers: [])
    static let find = Shortcut(keyCode: UInt32(kVK_ANSI_F), modifiers: [.command])
    static let copyImage = Shortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: [.shift, .command])
    static let getInfo = Shortcut(keyCode: UInt32(kVK_ANSI_I), modifiers: [.command])
    static let undo = Shortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: [.command])
    static let redo = Shortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: [.shift, .command])

    init(keyCode: UInt32, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection([.command, .shift, .option, .control])
    }

    init?(storedValue: String?) {
        let parts = storedValue?.split(separator: ":").compactMap { UInt32($0) } ?? []
        guard parts.count == 2 else { return nil }
        self.init(keyCode: parts[0], modifiers: NSEvent.ModifierFlags(rawValue: UInt(parts[1])))
    }

    var storedValue: String { "\(keyCode):\(modifiers.rawValue)" }

    var carbonModifiers: UInt32 {
        var result = 0
        if modifiers.contains(.command) { result |= cmdKey }
        if modifiers.contains(.shift) { result |= shiftKey }
        if modifiers.contains(.option) { result |= optionKey }
        if modifiers.contains(.control) { result |= controlKey }
        return UInt32(result)
    }

    /// The combination as shown in menus, for example "⌃⌥S".
    var displayString: String {
        var string = ""
        if modifiers.contains(.control) { string += "⌃" }
        if modifiers.contains(.option) { string += "⌥" }
        if modifiers.contains(.shift) { string += "⇧" }
        if modifiers.contains(.command) { string += "⌘" }
        return string + keyName
    }

    /// The key as an `NSMenuItem` key equivalent, so menus can show the shortcut natively.
    ///
    /// The space bar is given as the open-box glyph: a real space makes the menu spell out
    /// "Space", which does not line up with the single-glyph keys of other items. The
    /// shortcuts shown this way are global hot keys, so the menu only has to display them.
    var menuKeyEquivalent: String {
        switch Int(keyCode) {
        case kVK_Space: "␣"
        // The Escape character itself, which menus draw as ⎋.
        case kVK_Escape: "\u{1B}"
        default: keyName.lowercased()
        }
    }

    private var keyName: String {
        switch Int(keyCode) {
        case kVK_Space: return SystemString.spaceKey.text
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        default: break
        }
        // Ask the current keyboard layout which character the key produces.
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutData = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "?" }
        let layout = unsafeBitCast(layoutData, to: CFData.self) as Data
        var deadKeyState: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = layout.withUnsafeBytes { buffer in
            UCKeyTranslate(
                buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, 4, &length, &characters
            )
        }
        guard status == noErr, length > 0 else { return "?" }
        return String(utf16CodeUnits: characters, count: length).uppercased()
    }
}
