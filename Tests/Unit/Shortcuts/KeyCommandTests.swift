import AppKit
import Carbon.HIToolbox
import Testing
@testable import App

/// The overlay's commands are the keys that type their characters, in any keyboard layout.
@MainActor @Suite struct KeyCommandTests {
    /// A key press that types `characters`, made by the key at `keyCode`.
    private func press(_ characters: String, keyCode: Int, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(keyCode)
        ))
    }

    /// On Dvorak, F is typed by the key where a US keyboard has Y; ⌘F is that key.
    @Test func findIsTheKeyThatTypesF() throws {
        #expect(KeyCommand.find.matches(try press("f", keyCode: kVK_ANSI_Y, [.command])))
        #expect(!KeyCommand.find.matches(try press("u", keyCode: kVK_ANSI_F, [.command])))
    }

    /// Dvorak puts T on the physical K key. Neither Control nor Option alone is enough.
    @Test func theaterModeFollowsTheKeyboardLayout() throws {
        let toggle = KeyCommand.toggleTheaterMode
        #expect(toggle.matches(try press("t", keyCode: kVK_ANSI_K, [.control, .option])))
        #expect(!toggle.matches(try press("y", keyCode: kVK_ANSI_T, [.control, .option])))
        for flags: NSEvent.ModifierFlags in [[], .control, .option, [.control, .option, .shift], [.control, .option, .command]] {
            #expect(!toggle.matches(try press("t", keyCode: kVK_ANSI_T, flags)))
        }
        #expect(toggle.displayString == "⌃⌥T")
    }

    /// On a German keyboard "+" has a key of its own; on a US one it is Shift and "=".
    @Test func zoomInIsTheKeyThatTypesPlus() throws {
        #expect(KeyCommand.zoomIn.matches(try press("+", keyCode: kVK_ANSI_RightBracket, [.command])))
        #expect(KeyCommand.zoomIn.matches(try press("+", keyCode: kVK_ANSI_Equal, [.command, .shift])))
        #expect(KeyCommand.zoomInWithoutShift.matches(try press("=", keyCode: kVK_ANSI_Equal, [.command])))
        #expect(KeyCommand.zoomOut.matches(try press("-", keyCode: kVK_ANSI_Slash, [.command])))
    }

    /// Shift is a modifier of a letter's command: ⇧⌘C copies, ⌘C does not, ⇧⌘Z redoes.
    @Test func shiftTellsALettersCommandsApart() throws {
        #expect(KeyCommand.copyImage.matches(try press("C", keyCode: kVK_ANSI_I, [.command, .shift])))
        #expect(!KeyCommand.copyImage.matches(try press("c", keyCode: kVK_ANSI_I, [.command])))
        #expect(KeyCommand.redo.matches(try press("Z", keyCode: kVK_ANSI_Semicolon, [.command, .shift])))
        #expect(!KeyCommand.undo.matches(try press("Z", keyCode: kVK_ANSI_Semicolon, [.command, .shift])))
        #expect(KeyCommand.copyImage.displayString == "⇧⌘C")
    }
}
