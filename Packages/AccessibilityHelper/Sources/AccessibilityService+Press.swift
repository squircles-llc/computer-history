import ApplicationServices
import Foundation

extension AccessibilityService {
    /// Presses the button of the windows of the process `process` whose name is `name` or
    /// begins with it; `false` when none was found in time or the press was not taken.
    static func press(_ name: String, of process: pid_t) -> Bool {
        let deadline = ContinuousClock.now + .seconds(pressLimit)
        var visited = 0
        guard let windows = children(of: AXUIElementCreateApplication(process), kAXWindowsAttribute, before: deadline) else { return false }
        for window in windows {
            guard let button = button(named: name, in: window, depth: 0, visited: &visited, before: deadline) else { continue }
            return AccessibilityAPI.noted(AXUIElementPerformAction(button, kAXPressAction as CFString)) == .success
        }
        return false
    }

    /// Whether a button that says `said` of itself is the one named `name`. A row that
    /// leads to a list says its name first, then what it shows beside it.
    static func isButton(saying said: [String], named name: String) -> Bool {
        !name.isEmpty && said.contains { $0.hasPrefix(name) }
    }

    /// How long one search of an app's windows may take, the most elements it reads and
    /// the deepest level it goes to.
    private static let pressLimit = 1.5
    private static let pressElementLimit = 3000
    private static let pressDepthLimit = 40

    private static func button(named name: String, in element: AXUIElement, depth: Int, visited: inout Int, before deadline: ContinuousClock.Instant) -> AXUIElement? {
        visited += 1
        guard visited <= pressElementLimit, depth <= pressDepthLimit else { return nil }
        if string(kAXRoleAttribute, of: element, before: deadline) == kAXButtonRole {
            let said = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { string($0, of: element, before: deadline) }
            if isButton(saying: said, named: name) { return element }
        }
        for child in children(of: element, kAXChildrenAttribute, before: deadline) ?? [] {
            if let found = button(named: name, in: child, depth: depth + 1, visited: &visited, before: deadline) { return found }
        }
        return nil
    }

    private static func string(_ attribute: String, of element: AXUIElement, before deadline: ContinuousClock.Instant) -> String? {
        value(attribute, of: element, before: deadline) as? String
    }

    private static func children(of element: AXUIElement, _ attribute: String, before deadline: ContinuousClock.Instant) -> [AXUIElement]? {
        value(attribute, of: element, before: deadline) as? [AXUIElement]
    }

    /// The value of an attribute; `nil` when the element has none, the request failed or
    /// the time is over.
    private static func value(_ attribute: String, of element: AXUIElement, before deadline: ContinuousClock.Instant) -> AnyObject? {
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { return nil }
        guard AXUIElementSetMessagingTimeout(element, Float(Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18)) == .success else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}
