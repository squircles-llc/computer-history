import AppKit

/// A place in the interface that shows a popover, such as a button's. Each showing has a
/// popover of its own, which is let go when it closes.
///
/// A popover keeps its window in `NSApp.windows` for as long as the popover exists, shown or
/// not. When the app quits, AppKit closes every window in that list, and closing a popover's
/// window that way logs "`-close` should not be called on windows that the application did
/// not create or own". A popover that exists only while it is shown leaves no window behind.
@MainActor final class PopoverPlace: NSObject, NSPopoverDelegate {
    /// The popover shown, or closing; `nil` once it has closed.
    private(set) var popover: NSPopover?

    var isShown: Bool { popover?.isShown == true }

    /// What the popover shows, while it is shown.
    var contentViewController: NSViewController? { popover?.contentViewController }

    /// A popover is a window of its own; it takes the light or dark side of what it points into.
    func setAppearance(_ appearance: NSAppearance?) {
        popover?.appearance = appearance
    }

    /// Shows `controller` in a new popover, in place of any popover shown here. It closes when
    /// the user acts outside it.
    func show(_ controller: NSViewController, relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge) {
        close(animated: false)
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.appearance = view.effectiveAppearance
        popover.delegate = self
        self.popover = popover
        popover.show(relativeTo: rect, of: view, preferredEdge: preferredEdge)
    }

    /// Closes the popover, and lets it go. Without animation it is gone at once, as it must be
    /// before the app quits.
    func close(animated: Bool = true) {
        guard let popover else { return }
        // Shown, it fades out and is let go when it has closed.
        if animated, popover.isShown { return popover.close() }
        popover.animates = false
        popover.close()
        self.popover = nil
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === popover { popover = nil }
    }
}
