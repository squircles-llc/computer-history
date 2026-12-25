import CoreGraphics
import Foundation

/// Single elements of other apps, as the accessibility process asks about them. The real
/// ones are the Accessibility API's (`AccessibilityAPI`); a test gives elements of its own.
protocol AccessibilityElements: Sendable {
    associatedtype Element

    /// What the system finds at a point of the screen.
    func element(at point: CGPoint) -> Element?
    /// The element that has the keyboard, in whichever app has it.
    func focusedElement() -> AccessibilityRead<Element>
    /// The process that receives the keys now, as the window server names it; `nil` when it does
    /// not tell.
    func typingProcess() -> pid_t?
    /// The element that has the keyboard in a process, as that process says itself.
    func focusedElement(ofProcess process: pid_t) -> AccessibilityRead<Element>
    /// The process an element belongs to; `nil` when the system does not tell.
    func process(of element: Element) -> pid_t?
    /// The app of a process, as the system's list of running apps names it.
    func application(of process: pid_t) -> AccessibilityApplication
    /// What an element answers about an attribute that is text. It has none when it says
    /// so, does not know the attribute, or answers with something else.
    func read(_ attribute: String, of element: Element) -> AccessibilityRead<String>
    /// The window an element is in, when it names one.
    func window(of element: Element) -> Element?
}

extension AccessibilityElements {
    /// What an element answers about an attribute that is text; `nil` when it has none or
    /// the request failed.
    func text(_ attribute: String, of element: Element) -> String? {
        read(attribute, of: element).value
    }
}
