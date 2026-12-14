import AppKit
@testable import App

extension TimelineStripView {
    /// Puts the strip in a window as the overlay does: its scroll view in the window's view,
    /// and the strip in the scroll view.
    func place(in window: NSWindow) {
        window.contentView?.addSubview(scrollView)
        scrollView.ground.addSubview(self)
    }
}
