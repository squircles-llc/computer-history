import AppKit
import Carbon.HIToolbox

/// A button that shows a shortcut and records a new one when clicked.
final class ShortcutRecorderButton: NSButton {
    var shortcut: Shortcut? { didSet { updateTitle() } }
    var onChange: ((Shortcut?) -> Void)?

    private var isRecording = false { didSet { updateTitle() } }

    convenience init(shortcut: Shortcut?, onChange: @escaping (Shortcut?) -> Void) {
        self.init(title: "", target: nil, action: nil)
        self.shortcut = shortcut
        self.onChange = onChange
        bezelStyle = .rounded
        target = self
        action = #selector(beginRecording)
        widthAnchor.constraint(equalToConstant: 150).isActive = true
        updateTitle()
    }

    private func updateTitle() {
        title = isRecording
            ? String(localized: "Type Shortcut…", comment: "In Settings, Shortcuts: the title of the button that records a keyboard shortcut, while it waits for the keys.")
            : shortcut?.displayString ?? String(localized: "Record Shortcut", comment: "In Settings, Shortcuts: the title of the button that records a keyboard shortcut, while no shortcut is set.")
    }

    override var acceptsFirstResponder: Bool { true }

    @objc private func beginRecording() {
        isRecording = true
        window?.makeFirstResponder(self)
    }

    override func resignFirstResponder() -> Bool {
        isRecording = false
        return super.resignFirstResponder()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { return super.keyDown(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch Int(event.keyCode) {
        case kVK_Escape where modifiers.isEmpty:
            break
        case kVK_Delete where modifiers.isEmpty, kVK_ForwardDelete where modifiers.isEmpty:
            shortcut = nil
            onChange?(nil)
        default:
            // A global shortcut needs Command, Option or Control so it cannot fire while typing.
            guard !modifiers.isDisjoint(with: [.command, .option, .control]) else { return NSSound.beep() }
            let recorded = Shortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers)
            shortcut = recorded
            onChange?(recorded)
        }
        isRecording = false
    }
}
