import AppKit

/// Keep the real field editor but leave the system's text services out of tests of the
/// field. On resigning, AppKit otherwise checks pending text synchronously on the main
/// thread and can wait for its data detector to start on a lower priority thread.
final class FieldEditorTestWindow: NSWindow {
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        if accepted, let editor = firstResponder as? NSTextView, editor.isFieldEditor {
            editor.enabledTextCheckingTypes = 0
        }
        return accepted
    }
}
