import ApplicationServices
import Foundation

extension AccessibilityService {
    /// What the focused window of an app shows: the file it names as its document, and the
    /// address of the web page in it, if it holds one. `isWhole` is whether the search for
    /// the page came to its end.
    static func document(ofFocusedWindowOf process: pid_t) -> (url: String?, document: String?, isWhole: Bool) {
        guard let window = AccessibilityAPI.element(kAXFocusedWindowAttribute, of: AXUIElementCreateApplication(process)) else { return (nil, nil, true) }
        var value: AnyObject?
        let document = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &value) == .success ? value as? String : nil
        let page = PageSearch.address(from: window, limit: Date().addingTimeInterval(PageSearch.timeLimit)) { element in
            var values: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(element, [kAXRoleAttribute, kAXChildrenAttribute, "AXURL"] as CFArray, [], &values)
            guard result == .success, let values = values as? [AnyObject], values.count == 3 else { return result == .cannotComplete ? .notAnswering : .none }
            return .value(PageSearch.Node(role: values[0] as? String, children: values[1] as? [AXUIElement] ?? [], url: (values[2] as? URL)?.absoluteString))
        }
        return (page.url, document.flatMap { $0.isEmpty ? nil : $0 }, page.isWhole)
    }
}
