import AppKit
import Synchronization

/// Reports every window on screen, and which of them is in front. Safe to call from any
/// thread.
nonisolated final class WindowStateSource: StateSource {
    let kinds: Set<String> = [SpanRecord.windowKind]
    let readsScreen = true

    /// Asks an app what its focused window shows.
    private let reader: AccessibilityReader
    private let excludedApps = Mutex(ExcludedApps.none)

    /// What the front window was last found to show, reused while the same window keeps the
    /// same title, and the number of the uninterrupted observation it is of: each exclusion
    /// and each pause begins another. Only an answer is kept, never the lack of one.
    private let content = Mutex<(observation: Int, cached: (windowID: CGWindowID, title: String?, url: String?, document: String?)?)>((0, nil))
    /// The window that was in front the last time it was not one of this app's. This app's
    /// windows are never recorded, so while it is frontmost the screen still shows whatever
    /// was in use before.
    private let lastFrontWindowID = Mutex<CGWindowID?>(nil)
    /// The bundle identifier and name of each process seen, which do not change while it runs.
    private let applications = Mutex<[pid_t: (bundleID: String, name: String)]>([:])

    init(reader: AccessibilityReader) {
        self.reader = reader
    }

    func setExcludedApps(_ apps: ExcludedApps) {
        excludedApps.withLock { $0 = apps }
        stopListening()
    }

    func stopListening() {
        // A title and window number can stay the same across a change of document.
        content.withLock { $0 = ($0.observation + 1, nil) }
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
        var readings: [StateReading] = []
        for window in included {
            guard let id = window[kCGWindowNumber] as? CGWindowID, let pid = window[kCGWindowOwnerPID] as? pid_t,
                  let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  frame.width > 1, frame.height > 1 else { continue }
            let application = application(of: pid, fallbackName: window[kCGWindowOwnerName] as? String)
            let title = (window[kCGWindowName] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let isFront = id == frontID
            var value = WindowValue(
                bundleID: application.bundleID, applicationName: application.name, title: title,
                displayID: Self.display(of: frame), frame: [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) },
                isFront: isFront
            )
            if isFront {
                (value.url, value.document) = await content(
                    of: id, title: title, bundleID: application.bundleID, isAllowed: Permission.isAccessibilityAllowed
                ) { [reader] in
                    await reader.windowDocument(of: pid)
                }
            }
            readings.append(StateReading(kind: SpanRecord.windowKind, identifier: String(id), value: value, bundleID: application.bundleID))
        }
        applications.withLock { known in known = known.filter { livePIDs.contains($0.key) } }
        return readings
    }

    /// A cached address is valid only within one uninterrupted observation of the app, and
    /// only while the app may ask and is answered: what was found before does not stand for
    /// a time when nothing can be found.
    /// - Parameter isAllowed: Whether the app may use the Accessibility API.
    func content(
        of id: CGWindowID, title: String?, bundleID: String, isAllowed: Bool = true,
        read: () async -> Asked<(url: String?, document: String?, isWhole: Bool)>
    ) async -> (url: String?, document: String?) {
        guard !excludedApps.withLock({ $0.isExcluded(bundleID) }) else { return (nil, nil) }
        guard isAllowed else {
            content.withLock { $0.cached = nil }
            return (nil, nil)
        }
        let (observation, cached) = content.withLock { ($0.observation, $0.cached) }
        if let cached, cached.windowID == id, cached.title == title { return (cached.url, cached.document) }
        // A question that had no answer is asked again at the next read.
        guard case .answered(let found) = await read() else {
            content.withLock { $0.cached = nil }
            return (nil, nil)
        }
        // What was read across an exclusion or a pause is of the observation before it.
        let isCurrent = content.withLock { content in
            guard content.observation == observation else { return false }
            // A search for the page that did not come to its end is made again at the next
            // read: that no page was found then does not say that there is none.
            content.cached = found.url != nil || found.isWhole ? (id, title, found.url, found.document) : nil
            return true
        }
        return isCurrent ? (found.url, found.document) : (nil, nil)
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
}
