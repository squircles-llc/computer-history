import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Something the user did with the mouse, the keyboard or the clipboard, as the system
/// reported it, reduced to plain values that can cross to the recorder.
nonisolated enum InputEvent: Sendable {
    /// - Parameter location: In global display coordinates with a top-left origin.
    case mouseDown(button: MouseButton, location: CGPoint, clickCount: Int, modifiers: [Modifier])
    case mouseUp(button: MouseButton, location: CGPoint)
    /// - Parameters:
    ///   - characters: What the key types with the modifiers held, if anything.
    ///   - name: The key without modifiers in the keyboard layout, for naming a shortcut.
    ///   - keyCode: The key's place on the keyboard, whatever the layout.
    ///
    /// The event does not say which app the key went to: what a listener is told as the
    /// process of a key is the listener's own. The recorder asks which element has the
    /// keyboard (`InputContext.keyboard`).
    case keyDown(characters: String, name: String, keyCode: UInt16, modifiers: [Modifier], isRepeat: Bool)
    /// - Parameters:
    ///   - files: The files copied, when what was copied is files.
    ///   - apps: The apps that were in front while the copy was made, by bundle identifier,
    ///     one of which made it; none when only the app in front now is known.
    case clipboard(types: [String], text: String?, files: [URL], apps: Set<String> = [])

    /// Whether the event is recorded under the app in front when nothing else names its
    /// app: a press, a copy and a key. A release belongs to its press.
    var belongsToAppInFront: Bool {
        if case .mouseUp = self { false } else { true }
    }

    /// Shortcuts and clicks remain events when the user turns off typed text.
    var recordingSwitch: RecordingSwitch? {
        switch self {
        case .keyDown(_, _, let keyCode, let modifiers, _):
            return Self.isCommand(keyCode: keyCode, modifiers: modifiers) ? nil : .typedText
        case .clipboard: return .clipboard
        case .mouseDown, .mouseUp: return nil
        }
    }

    static func isCommand(keyCode: UInt16, modifiers: [Modifier]) -> Bool {
        modifiers.contains(.command) || modifiers.contains(.control)
            || [kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape].contains(Int(keyCode))
    }

    enum MouseButton: String, Sendable, Encodable {
        case left, right, other
    }

    /// A modifier key held, by its identifier, in the order the system's menus show them.
    enum Modifier: String, Sendable, Encodable, CaseIterable {
        case control, option, shift, command

        var symbol: String {
            switch self {
            case .control: "⌃"
            case .option: "⌥"
            case .shift: "⇧"
            case .command: "⌘"
            }
        }

        static func symbols(_ modifiers: [Modifier]) -> String {
            allCases.filter(modifiers.contains).map(\.symbol).joined()
        }
    }

    /// How a key is shown, as the system's menus show it: a symbol for a key that has one
    /// (arrows, delete, tab, return, escape, page and line keys), F1 to F20, and otherwise
    /// the key's character in the keyboard layout.
    static func keyName(keyCode: UInt16, character: String) -> String {
        switch Int(keyCode) {
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_UpArrow: "↑"
        case kVK_DownArrow: "↓"
        case kVK_Delete: "⌫"
        case kVK_ForwardDelete: "⌦"
        case kVK_Tab: "⇥"
        case kVK_Return: "↩"
        case kVK_ANSI_KeypadEnter: "⌤"
        case kVK_Escape: "⎋"
        case kVK_PageUp: "⇞"
        case kVK_PageDown: "⇟"
        case kVK_Home: "↖"
        case kVK_End: "↘"
        case kVK_ANSI_KeypadClear: "⌧"
        // A space is "Space" in the system's menus; "␣" keeps it one mark, as the others are.
        case kVK_Space: "␣"
        default: functionKeys[Int(keyCode)].map { "F\($0)" } ?? character.uppercased()
        }
    }

    private static let functionKeys: [Int: Int] = [
        kVK_F1: 1, kVK_F2: 2, kVK_F3: 3, kVK_F4: 4, kVK_F5: 5, kVK_F6: 6, kVK_F7: 7, kVK_F8: 8, kVK_F9: 9, kVK_F10: 10,
        kVK_F11: 11, kVK_F12: 12, kVK_F13: 13, kVK_F14: 14, kVK_F15: 15, kVK_F16: 16, kVK_F17: 17, kVK_F18: 18, kVK_F19: 19, kVK_F20: 20,
    ]
}
