import AppKit
import ApplicationServices
import Synchronization

/// Reports every window on screen, and which of them is in front. Safe to call from any
/// thread.
nonisolated final class WindowStateSource: StateSource {
    private static let browserBundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
        "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser", "com.microsoft.edgemac",
        "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "com.kagi.kagimacOS",
    ]

    let kinds: Set<String> = [SpanRecord.windowKind]

    /// What the front window was last found to show, reused while the same window keeps
    /// the same title.
    private let cachedContent = Mutex<(windowID: CGWindowID, title: String?, url: String?, document: String?)?>(nil)
    /// The window that was in front the last time it was not one of this app's. This app's
    /// windows are never recorded, so while it is frontmost the screen still shows whatever
    /// was in use before.
    private let lastFrontWindowID = Mutex<CGWindowID?>(nil)
    /// The bundle identifier and name of each process seen, which do not change while it runs.
    private let applications = Mutex<[pid_t: (bundleID: String, name: String)]>([:])

    func read() async -> [StateReading] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // Windows are listed front to back; layer 0 holds ordinary app windows.
        let visible = windows.filter {
            $0[kCGWindowLayer] as? Int == 0 && $0[kCGWindowOwnerPID] as? pid_t != ownPID
                && ($0[kCGWindowAlpha] as? Double ?? 1) > 0
        }
        var frontID = visible.first { $0[kCGWindowOwnerPID] as? pid_t == frontPID }?[kCGWindowNumber] as? CGWindowID
        if frontPID == ownPID {
            frontID = lastFrontWindowID.withLock { $0 }
        } else {
            lastFrontWindowID.withLock { $0 = frontID }
        }
        var livePIDs: Set<pid_t> = []
        let readings = visible.compactMap { window -> StateReading? in
            guard let id = window[kCGWindowNumber] as? CGWindowID, let pid = window[kCGWindowOwnerPID] as? pid_t,
                  let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  frame.width > 1, frame.height > 1 else { return nil }
            livePIDs.insert(pid)
            let application = application(of: pid, fallbackName: window[kCGWindowOwnerName] as? String)
            let title = (window[kCGWindowName] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let isFront = id == frontID
            var value = WindowValue(
                bundleID: application.bundleID, applicationName: application.name, title: title,
                displayID: Self.display(of: frame), frame: [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) },
                isFront: isFront
            )
            if isFront, AXIsProcessTrusted() {
                let isBrowser = Self.browserBundleIDs.contains(application.bundleID)
                (value.url, value.document) = cachedContent.withLock { cached in
                    if let cached, cached.windowID == id, cached.title == title { return (cached.url, cached.document) }
                    let content = content(ofFocusedWindowOf: pid, isBrowser: isBrowser)
                    cached = (id, title, content.url, content.document)
                    return content
                }
            }
            return StateReading(kind: SpanRecord.windowKind, identifier: String(id), value: value, bundleID: application.bundleID)
        }
        applications.withLock { known in known = known.filter { livePIDs.contains($0.key) } }
        return readings
    }

    private func application(of pid: pid_t, fallbackName: String?) -> (bundleID: String, name: String) {
        applications.withLock { known in
            if let application = known[pid] { return application }
            let running = NSRunningApplication(processIdentifier: pid)
            let bundleID = running?.bundleIdentifier ?? ""
            let application = (bundleID, running?.localizedName ?? fallbackName ?? bundleID)
            known[pid] = application
            return application
        }
    }

    /// The display that holds the middle of a frame given in global display coordinates.
    private static func display(of frame: CGRect) -> CGDirectDisplayID {
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        let found = CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &display, &count) == .success && count > 0
        return found ? display : CGMainDisplayID()
    }

    /// What the focused window of an app shows: the file it names as its document, and in
    /// a browser the web page, found by walking the window's accessibility tree.
    private func content(ofFocusedWindowOf pid: pid_t, isBrowser: Bool) -> (url: String?, document: String?) {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.25)
        guard let window = attribute(kAXFocusedWindowAttribute, of: application) else { return (nil, nil) }
        let document = attribute(kAXDocumentAttribute, of: window as! AXUIElement) as? String
        return (isBrowser ? browserURL(in: window as! AXUIElement) : nil, document.flatMap { $0.isEmpty ? nil : $0 })
    }

    private func browserURL(in window: AXUIElement) -> String? {
        var queue = [window]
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
