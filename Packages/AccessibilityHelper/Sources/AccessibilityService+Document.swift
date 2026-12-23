import ApplicationServices
import Foundation
import Synchronization

extension AccessibilityService {
    /// Where the pages were in the windows asked about. One window is asked at a time, so
    /// that two answers about one window never leave what the earlier one found.
    private static let pages = Mutex(PageSearch.Memory<AccessibilityTree.Element>())

    /// What the focused window of an app shows: the file it names as its document, and the
    /// address of the web page in it, if it holds one.
    static func document(ofFocusedWindowOf process: pid_t, observation: Int) -> (url: String?, document: String?) {
        guard let window = AccessibilityAPI.element(kAXFocusedWindowAttribute, of: AXUIElementCreateApplication(process)) else { return (nil, nil) }
        var values: CFArray?
        let named = AXUIElementCopyMultipleAttributeValues(window, [kAXDocumentAttribute, kAXTitleAttribute] as CFArray, [], &values) == .success
            ? values as? [AnyObject] : nil
        let document = (named?.first as? String).flatMap { $0.isEmpty ? nil : $0 }
        let url = page(in: AccessibilityTree.Element(element: window), title: named?.last as? String, observation: observation)
        return (url ?? webAddress(document), document)
    }

    /// A document that is a web page's address. While a page loads, its element can be
    /// missing or say no address, and the window of some browsers names it all the same.
    static func webAddress(_ document: String?) -> String? {
        document.flatMap { ["http", "https"].contains(URL(string: $0)?.scheme?.lowercased()) ? $0 : nil }
    }

    /// The address of the web page in a window.
    /// - Parameter observation: `nil` for the one that is going on.
    static func page(in window: AccessibilityTree.Element, title: String?, observation: Int?) -> String? {
        pages.withLock { pages in pages.address(in: window, title: title, observation: observation) { element in
            var values: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(element.element, [kAXRoleAttribute, kAXChildrenAttribute, "AXURL"] as CFArray, [], &values)
            guard result == .success, let values = values as? [AnyObject], values.count == 3 else { return result == .cannotComplete ? .notAnswering : .none }
            return .value(PageSearch.Node(role: values[0] as? String, children: (values[1] as? [AXUIElement] ?? []).map(AccessibilityTree.Element.init), url: (values[2] as? URL)?.absoluteString))
        } }
    }
}
