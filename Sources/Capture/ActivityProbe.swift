import AppKit
import ApplicationServices
import Synchronization

/// What the user is looking at: the frontmost app, its window, and where that window is.
nonisolated struct ActivityContext: Sendable, Equatable {
    var bundleID: String
    var appName: String
    var windowTitle: String?
    var url: String?
    var displayID: CGDirectDisplayID
}

/// What is frontmost at one moment, and where on the displays its window is.
nonisolated struct ActivitySnapshot: Sendable {
    var context: ActivityContext
    /// The frontmost window's frame in global display coordinates, when it is known.
    var windowFrame: CGRect?
}

/// Reads the current `ActivitySnapshot` from the system. Safe to call from any thread.
nonisolated final class ActivityProbe: Sendable {
    private static let browserBundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
        "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser", "com.microsoft.edgemac",
        "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "com.kagi.kagimacOS",
    ]

    /// The last browser lookup, reused while the same window keeps the same title.
    private let cachedURL = Mutex<(pid: pid_t, title: String?, url: String?)?>(nil)
    /// The last snapshot that was not of this app. This app's windows are never recorded, so
    /// while it is frontmost the screen still shows whatever was in use before.
    private let lastForeignSnapshot = Mutex<ActivitySnapshot?>(nil)

    func snapshot() -> ActivitySnapshot {
        guard let application = NSWorkspace.shared.frontmostApplication else {
            return ActivitySnapshot(
                context: ActivityContext(bundleID: "", appName: "Unknown Application", displayID: CGMainDisplayID())
            )
        }
        if application.processIdentifier == ProcessInfo.processInfo.processIdentifier,
           let snapshot = lastForeignSnapshot.withLock({ $0 }) {
            return snapshot
        }
        let pid = application.processIdentifier
        let bundleID = application.bundleIdentifier ?? ""
        let window = frontWindow(of: pid)
        var context = ActivityContext(
            bundleID: bundleID,
            appName: application.localizedName ?? bundleID,
            windowTitle: window?.title,
            displayID: window?.displayID ?? CGMainDisplayID()
        )
        if Self.browserBundleIDs.contains(bundleID), AXIsProcessTrusted() {
            context.url = cachedURL.withLock { cached in
                if let cached, cached.pid == pid, cached.title == context.windowTitle { return cached.url }
                let url = browserURL(of: pid)
                cached = (pid, context.windowTitle, url)
                return url
            }
        }
        let snapshot = ActivitySnapshot(context: context, windowFrame: window?.frame)
        lastForeignSnapshot.withLock { $0 = snapshot }
        return snapshot
    }

    private func frontWindow(of pid: pid_t) -> (title: String?, displayID: CGDirectDisplayID, frame: CGRect?)? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        // Windows are listed front to back; layer 0 holds ordinary app windows.
        guard let window = windows.first(where: {
            $0[kCGWindowOwnerPID] as? pid_t == pid && $0[kCGWindowLayer] as? Int == 0
        }) else { return nil }
        var displayID = CGMainDisplayID()
        let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        if let bounds = frame {
            var matchingDisplay = CGDirectDisplayID()
            var count: UInt32 = 0
            if CGGetDisplaysWithPoint(CGPoint(x: bounds.midX, y: bounds.midY), 1, &matchingDisplay, &count) == .success,
               count > 0 {
                displayID = matchingDisplay
            }
        }
        let title = (window[kCGWindowName] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (title, displayID, frame)
    }

    /// Finds the web page shown in the focused window by walking its accessibility tree.
    private func browserURL(of pid: pid_t) -> String? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.25)
        guard let window = attribute(kAXFocusedWindowAttribute, of: application) else { return nil }
        var queue = [window as! AXUIElement]
        var visited = 0
        while !queue.isEmpty, visited < 400 {
            let element = queue.removeFirst()
            visited += 1
            if attribute(kAXRoleAttribute, of: element) as? String == "AXWebArea" {
                return (attribute("AXURL", of: element) as? URL)?.absoluteString
            }
            if let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }

    private func attribute(_ name: String, of element: AXUIElement) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
