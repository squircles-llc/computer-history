import ApplicationServices
import OSLog
import Synchronization

/// The Accessibility API's own elements. They exist only in the accessibility process: a
/// request can be answered by the process that asks, in the asking thread, when what it asks
/// about turns out to be its own, and the system decides that, not the caller. The
/// system-wide element's questions go to whichever app is at the point or has the keyboard;
/// a question asked of another app's element is passed on to the process that draws a view
/// in that app's window.
struct AccessibilityAPI: AccessibilityElements {
    func element(at point: CGPoint) -> AXUIElement? {
        var found: AXUIElement?
        guard Self.noted(AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found)) == .success else { return nil }
        return found
    }

    func focusedElement() -> AccessibilityRead<AXUIElement> {
        focusedElement(of: AXUIElementCreateSystemWide())
    }

    func typingProcess() -> pid_t? {
        let process = TypingProcess.current
        if process == nil { Self.logger.notice("The system-wide element did not say who has the keyboard, and no app receives the keys.") }
        return process
    }

    func focusedElement(ofProcess process: pid_t) -> AccessibilityRead<AXUIElement> {
        let answer = focusedElement(of: AXUIElementCreateApplication(process))
        // One line for each time, so that the log tells how often this way is needed and helps.
        let told = switch answer {
        case .value: "it told"
        case .none: "it named no element"
        case .unknown(let error): "error \(error)"
        }
        Self.logger.notice("The system-wide element did not say who has the keyboard, so the app that receives the keys was asked: \(told, privacy: .public).")
        return answer
    }

    private func focusedElement(of element: AXUIElement) -> AccessibilityRead<AXUIElement> {
        var value: AnyObject?
        switch Self.noted(AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &value)) {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .none }
            return .value(value as! AXUIElement)
        case .noValue, .attributeUnsupported: return .none
        case let error: return .unknown(error: error.rawValue)
        }
    }

    func process(of element: AXUIElement) -> pid_t? {
        var process: pid_t = 0
        return AXUIElementGetPid(element, &process) == .success ? process : nil
    }

    func application(of process: pid_t) -> AccessibilityApplication {
        ProcessApplication.of(process)
    }

    func read(_ attribute: String, of element: AXUIElement) -> AccessibilityRead<String> {
        var value: AnyObject?
        switch Self.noted(AXUIElementCopyAttributeValue(element, attribute as CFString, &value)) {
        case .success: return (value as? String).map { .value($0) } ?? .none
        case .noValue, .attributeUnsupported: return .none
        case let error: return .unknown(error: error.rawValue)
        }
    }

    func window(of element: AXUIElement) -> AXUIElement? {
        Self.element(kAXWindowAttribute, of: element)
    }

    static func element(_ attribute: String, of element: AXUIElement) -> AXUIElement? {
        var value: AnyObject?
        guard noted(AXUIElementCopyAttributeValue(element, attribute as CFString, &value)) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static let logger = Logger(subsystem: "Accessibility", category: "AccessibilityAPI")
    private static let results = Mutex<Set<Int32>>([])

    /// Says in the log, the first time in this run, that a request ended in each way: that
    /// an app answered, and each error. The system can let the process ask some apps and
    /// not others, and the log is where a request that it does not let through shows.
    @discardableResult
    static func noted(_ result: AXError) -> AXError {
        guard results.withLock({ $0.insert(result.rawValue).inserted }) else { return result }
        switch result {
        case .success: logger.notice("A request of the Accessibility API was answered by an app.")
        case .apiDisabled, .notImplemented:
            logger.fault("A request of the Accessibility API was not let through to an app: error \(result.rawValue, privacy: .public).")
        default: logger.notice("A request of the Accessibility API ended with error \(result.rawValue, privacy: .public), for the first time in this run.")
        }
        return result
    }
}
