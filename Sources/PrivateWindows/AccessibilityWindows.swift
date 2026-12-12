import ApplicationServices
import OSLog

/// The window server's number of a window read through the Accessibility API, so that a
/// window an app gives that way is judged as the same window in the window server's list.
///
/// The number comes from `_AXUIElementGetWindow`, a private function of the Accessibility
/// framework, looked up by name. Without it no window can be matched, so a window of a covered
/// browser read that way counts as an element in no window: private while its browser has a
/// private window open.
nonisolated enum AccessibilityWindows {
    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let getWindow: GetWindow? = {
        let function = dlsym(dlopen(nil, RTLD_NOW), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: GetWindow.self) }
        if function == nil {
            Logger(subsystem: "PrivateWindows", category: "AccessibilityWindows")
                .fault("_AXUIElementGetWindow is missing; windows read through the Accessibility API cannot be matched to the window server's")
        }
        return function
    }()

    /// The window server's number of an accessibility window; `nil` when it cannot be read.
    static func number(of window: AXUIElement) -> CGWindowID? {
        var number: CGWindowID = 0
        guard let getWindow, getWindow(window, &number) == .success, number != 0 else { return nil }
        return number
    }

    /// The number of the window an element is in, or of the window itself; `nil` when it
    /// cannot be read.
    static func number(ofWindowOf element: AXUIElement) -> CGWindowID? {
        var value: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &value) == .success, let value,
           CFGetTypeID(value) == AXUIElementGetTypeID() {
            return number(of: value as! AXUIElement)
        }
        return number(of: element)
    }

    /// The number of an app's focused window; `nil` when it cannot be read.
    static func focusedWindowNumber(of processID: pid_t) -> CGWindowID? {
        AccessibilityMessaging.prepare()
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(processID), kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return number(of: value as! AXUIElement)
    }
}
