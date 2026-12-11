import AppKit

extension NSView {
    /// Every view of a kind inside this one, in the order of the view tree, the outer first.
    func descendants<View: NSView>(ofType type: View.Type) -> [View] {
        subviews.flatMap { subview in ((subview as? View).map { [$0] } ?? []) + subview.descendants(ofType: type) }
    }
}
