import AppKit
import ApplicationServices
import Synchronization

/// Reports every window on screen, and which of them is in front. Safe to call from any
/// thread.
///
/// A private browser window is reported as private, with no title, address or document
/// (`PrivateWindows`): that it was there is the truth of the moment, what it showed is not
/// recorded.
nonisolated final class WindowStateSource: StateSource {
    let kinds: Set<String> = [SpanRecord.windowKind]
    let readsScreen = true

    private let privateWindows: PrivateWindows
    private let excludedApps = Mutex(ExcludedApps.none)

    init(privateWindows: PrivateWindows) {
        self.privateWindows = privateWindows
    }

    /// What the front window was last found to show, reused while the same window keeps
    /// the same title.
    private let cachedContent = Mutex<(windowID: CGWindowID, title: String?, url: String?, document: String?)?>(nil)
    /// The window that was in front the last time it was not one of this app's. This app's
    /// windows are never recorded, so while it is frontmost the screen still shows whatever
    /// was in use before.
    private let lastFrontWindowID = Mutex<CGWindowID?>(nil)
    /// The bundle identifier and name of each process seen, which do not change while it runs.
    private let applications = Mutex<[pid_t: (bundleID: String, name: String)]>([:])

    func setExcludedApps(_ apps: ExcludedApps) {
        excludedApps.withLock { $0 = apps }
        stopListening()
    }

    func stopListening() {
        // A title and window number can stay the same across a change of document.
        cachedContent.withLock { $0 = nil }
        lastFrontWindowID.withLock { $0 = nil }
        applications.withLock { $0.removeAll() }
    }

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
        // Determine the actual front window first. An excluded one in front does
        // not make the next window in the list the focused window.
        let excluded = excludedApps.withLock { $0 }
        let included = visible.filter { window in
            guard let pid = window[kCGWindowOwnerPID] as? pid_t else { return false }
            livePIDs.insert(pid)
            let app = application(of: pid, fallbackName: window[kCGWindowOwnerName] as? String)
            return !excluded.isExcluded(app.bundleID)
        }
        // Every window is judged at once, so that a browser is asked about its windows at most
        // once a reading.
        let privacy = privateWindows.privacy(of: included.compactMap { window in
            guard let id = window[kCGWindowNumber] as? CGWindowID, let pid = window[kCGWindowOwnerPID] as? pid_t else { return nil }
            return PrivateWindows.Window(id: id, processID: pid, bundleID: application(of: pid, fallbackName: window[kCGWindowOwnerName] as? String).bundleID)
        })
        let readings = included.compactMap { window -> StateReading? in
            guard let id = window[kCGWindowNumber] as? CGWindowID, let pid = window[kCGWindowOwnerPID] as? pid_t,
                  let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  frame.width > 1, frame.height > 1 else { return nil }
            let application = application(of: pid, fallbackName: window[kCGWindowOwnerName] as? String)
            let title = (window[kCGWindowName] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let isFront = id == frontID
            var value = WindowValue(
                bundleID: application.bundleID, applicationName: application.name, title: title,
                displayID: Self.display(of: frame), frame: [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) },
                isFront: isFront
            )
            if case true?? = privacy[id] {
                value.title = nil
                value.isPrivate = true
            } else if case nil? = privacy[id] {
                // The window may be private: what it shows is not recorded, and frames leave
                // it out, so no text of a frame is its own.
                value.title = nil
                value.frame = nil
            } else if isFront, AXIsProcessTrusted() {
                (value.url, value.document) = content(of: id, title: title, bundleID: application.bundleID) {
                    content(ofFocusedWindowOf: pid, bundleID: application.bundleID)
                }
            }
            return StateReading(kind: SpanRecord.windowKind, identifier: String(id), value: value, bundleID: application.bundleID)
        }
        applications.withLock { known in known = known.filter { livePIDs.contains($0.key) } }
        return readings
    }

    /// A cached address is valid only within one uninterrupted observation of the app.
    func content(
        of id: CGWindowID, title: String?, bundleID: String, read: () -> (url: String?, document: String?)
    ) -> (url: String?, document: String?) {
        guard !excludedApps.withLock({ $0.isExcluded(bundleID) }) else { return (nil, nil) }
        return cachedContent.withLock { cached in
            if let cached, cached.windowID == id, cached.title == title { return (cached.url, cached.document) }
            let content = read()
            cached = (id, title, content.url, content.document)
            return content
        }
    }

    private func application(of pid: pid_t, fallbackName: String?) -> (bundleID: String, name: String) {
        applications.withLock { known in
            if let application = known[pid] { return application }
            let running = NSRunningApplication(processIdentifier: pid)
            let bundleID = running?.bundleIdentifier ?? ""
            let application = (bundleID, running?.localizedName ?? fallbackName ?? bundleID)
            // Only a found identifier is kept: one not found yet is looked up again.
            if !bundleID.isEmpty { known[pid] = application }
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

    /// What the focused window of an app shows: the file it names as its document, and the
    /// address of the web page in it, if it holds one; neither for a private window, or one
    /// that may be: the focused window need not be the one listed in front.
    private func content(ofFocusedWindowOf pid: pid_t, bundleID: String) -> (url: String?, document: String?) {
        AccessibilityMessaging.prepare()
        let application = AXUIElementCreateApplication(pid)
        guard let window = attribute(kAXFocusedWindowAttribute, of: application) else { return (nil, nil) }
        let element = window as! AXUIElement
        guard !privateWindows.leavesOut(processID: pid, bundleID: bundleID, windowID: AccessibilityWindows.number(of: element)) else { return (nil, nil) }
        let document = attribute(kAXDocumentAttribute, of: element) as? String
        return (pageAddress(in: element), document.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// The address of the first web page found in a window. Every web engine presents a
    /// page as an element with the web area role that carries its address, so this needs
    /// no list of browsers and also finds the page of an app that is built on a web view.
    /// The search goes level by level and gives up after `searchLimit` elements; each
    /// element costs one message to its app, and is asked once however many paths lead
    /// to it.
    private func pageAddress(in window: AXUIElement) -> String? {
        let names = [kAXRoleAttribute, kAXChildrenAttribute, "AXURL"] as CFArray
        var queue = [window]
        var seen: Set<AXUIElement> = [window]
        var visited = 0
        while !queue.isEmpty, visited < Self.searchLimit {
            let element = queue.removeFirst()
            visited += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
                  let values = values as? [AnyObject], values.count == 3 else { continue }
            if values[0] as? String == "AXWebArea" {
                return (values[2] as? URL)?.absoluteString
            }
            if let children = values[1] as? [AXUIElement] {
                queue.append(contentsOf: children.filter { seen.insert($0).inserted })
            }
        }
        return nil
    }

    private static let searchLimit = 400

    private func attribute(_ name: String, of element: AXUIElement) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
