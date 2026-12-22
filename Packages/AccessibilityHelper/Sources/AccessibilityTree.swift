import ApplicationServices
import Foundation
import Synchronization

/// Another app's accessibility tree. Each question is a message to that app, which pays
/// for the answer.
struct AccessibilityTree: WindowContentTree, Sendable {
    /// An accessibility element. It is a reference to an object in another process, and
    /// messages to it may be sent from any thread.
    struct Element: Hashable, @unchecked Sendable {
        let element: AXUIElement
    }

    /// How many threads ask for the attributes of a list of elements. An app answers
    /// messages from several threads faster than from one, up to about four.
    static let threadCount = 4

    private static let texts = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute]

    func focusedWindow(ofProcess pid: pid_t) -> Element? {
        var focused: AnyObject?
        let application = AXUIElementCreateApplication(pid)
        guard AccessibilityAPI.noted(AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &focused)) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        return Element(element: focused as! AXUIElement)
    }

    /// What a window says it shows. An answer that fails leaves out what it was asked.
    func window(_ element: Element) -> AccessibilityWindow {
        var values: CFArray?
        let names = [kAXTitleAttribute, kAXDocumentAttribute] as CFArray
        AXUIElementCopyMultipleAttributeValues(element.element, names, [], &values)
        let found = (values as? [AnyObject]) ?? []
        func text(_ index: Int) -> String? { found.count == 2 ? found[index] as? String : nil }
        return AccessibilityWindow(id: CFHash(element.element), title: text(0), document: text(1))
    }

    func attributes(ofEach elements: [Element], with relation: WindowContentRelation) -> [WindowContentAnswer<WindowContentAttributes<Element>>] {
        let names = Self.texts + [relation == .children ? kAXChildrenAttribute : kAXParentAttribute]
        guard elements.count > 1 else { return elements.map { Self.attributes(of: $0, names: names as CFArray) } }
        let threadCount = min(Self.threadCount, elements.count)
        let answers = Mutex([WindowContentAnswer<WindowContentAttributes<Element>>](repeating: .none, count: elements.count))
        // Once the app has failed to answer one message, the others would each wait as long.
        let isAnswering = Atomic(true)
        DispatchQueue.concurrentPerform(iterations: threadCount) { thread in
            let names = names as CFArray
            var found: [(Int, WindowContentAnswer<WindowContentAttributes<Element>>)] = []
            for index in stride(from: thread, to: elements.count, by: threadCount) {
                guard isAnswering.load(ordering: .relaxed) else {
                    found.append((index, .notAnswering))
                    continue
                }
                let answer = Self.attributes(of: elements[index], names: names)
                if case .notAnswering = answer { isAnswering.store(false, ordering: .relaxed) }
                found.append((index, answer))
            }
            answers.withLock { answers in
                for (index, answer) in found { answers[index] = answer }
            }
        }
        return answers.withLock { $0 }
    }

    func descendants(ofWebArea element: Element) -> WindowContentAnswer<[Element]> {
        let predicate: [String: Any] = [
            "AXSearchKey": "AXAnyTypeSearchKey", "AXDirection": "AXDirectionNext", "AXResultsLimit": 1_000_000,
            "AXImmediateDescendantsOnly": false,
        ]
        // The answer holds every element of the page, so it takes far longer than any other.
        AXUIElementSetMessagingTimeout(element.element, AccessibilityMessaging.searchTimeout)
        defer { AXUIElementSetMessagingTimeout(element.element, 0) }
        var found: AnyObject?
        let result = AXUIElementCopyParameterizedAttributeValue(
            element.element, "AXUIElementsForSearchPredicate" as CFString, predicate as CFDictionary, &found
        )
        if result == .cannotComplete { return .notAnswering }
        // A tree that does not know the search, or finds nothing in a page, is read element by element.
        guard result == .success, let found = found as? [AXUIElement], !found.isEmpty else { return .none }
        return .value(found.map(Element.init))
    }

    /// Whether what stands for one attribute in an answer about several says that the
    /// request for it failed. That the element has no such attribute is an answer.
    static func isFailure(_ slot: AnyObject) -> Bool {
        guard CFGetTypeID(slot) == AXValueGetTypeID() else { return false }
        let value = slot as! AXValue
        var error = AXError.success
        guard AXValueGetType(value) == .axError, AXValueGetValue(value, .axError, &error) else { return false }
        return error != .noValue && error != .attributeUnsupported
    }

    private static func attributes(of element: Element, names: CFArray) -> WindowContentAnswer<WindowContentAttributes<Element>> {
        var values: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(element.element, names, [], &values)
        if result == .cannotComplete { return .notAnswering }
        guard result == .success, let values = values as? [AnyObject], values.count == 6 else { return .none }
        var attributes = WindowContentAttributes<Element>(
            role: values[0] as? String, subrole: values[1] as? String, isSubroleKnown: !Self.isFailure(values[1]),
            title: values[2] as? String, value: values[3] as? String, description: values[4] as? String
        )
        if let children = values[5] as? [AXUIElement] {
            attributes.children = children.map(Element.init)
        } else if CFGetTypeID(values[5]) == AXUIElementGetTypeID() {
            attributes.parent = Element(element: values[5] as! AXUIElement)
        }
        return .value(attributes)
    }
}
