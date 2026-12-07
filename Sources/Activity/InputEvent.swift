import CoreGraphics
import Foundation

/// Something the user did with the mouse, the keyboard or the clipboard, as the system
/// reported it, reduced to plain values that can cross to the recorder.
nonisolated enum InputEvent: Sendable {
    /// - Parameter location: In global display coordinates with a top-left origin.
    case mouseDown(button: MouseButton, location: CGPoint, clickCount: Int, modifiers: String)
    case mouseUp(button: MouseButton, location: CGPoint)
    /// - Parameters:
    ///   - characters: What the key types with the modifiers held, if anything.
    ///   - name: The key without modifiers, for naming a shortcut.
    case keyDown(characters: String, name: String, keyCode: UInt16, modifiers: String, isCommand: Bool, isRepeat: Bool)
    case clipboard(types: [String], text: String?)

    enum MouseButton: String, Sendable, Encodable {
        case left, right, other
    }
}
