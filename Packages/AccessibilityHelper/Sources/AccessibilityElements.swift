import CoreGraphics
import Foundation

/// Single elements of other apps, as the accessibility process asks about them. The real
/// ones are the Accessibility API's (`AccessibilityAPI`); a test gives elements of its own.
protocol AccessibilityElements: Sendable {
    associatedtype Element

    /// What the system finds at a point of the screen.
    func element(at point: CGPoint) -> Element?
    /// The element that has the keyboard, in whichever app has it.
    func focusedElement() -> Element?
    /// The process an element belongs to; `nil` when the system does not tell.
    func process(of element: Element) -> pid_t?
    /// What an element answers about an attribute that is text; `nil` when it has none,
    /// does not answer, or answers with something else.
    func text(_ attribute: String, of element: Element) -> String?
    /// The window an element is in, when it names one.
    func window(of element: Element) -> Element?
}
