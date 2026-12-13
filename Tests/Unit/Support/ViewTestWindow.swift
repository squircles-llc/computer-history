import AppKit

/// A window for testing a view controller off screen. AppKit can keep a closed window
/// alive through the drawing of its buttons. Remove the controller and its views first
/// so the window no longer owns them.
final class ViewTestWindow: NSWindow {
    /// A layout needs a view hierarchy but can wait until display to allocate a window
    /// number. For events use AppKit's contentViewController initializer instead.
    convenience init(layoutOf controller: NSViewController) {
        self.init(
            contentRect: controller.view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: true
        )
        isReleasedWhenClosed = false
        contentViewController = controller
        center()
    }

    override func close() {
        contentView = NSView()
        super.close()
    }
}
