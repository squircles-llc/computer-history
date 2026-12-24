import AppKit
import Synchronization

/// Reports every window on screen, and which of them is in front. While the screen is locked
/// it reports none: the system still lists the windows behind the lock screen, but nobody
/// sees them. Safe to call from any thread.
nonisolated final class WindowStateSource: StateSource {
    let kinds: Set<String> = [SpanRecord.windowKind]
    let readsScreen = true

    /// Asks an app what its focused window shows.
    private let reader: AccessibilityReader
    private let isScreenLocked: @Sendable () -> Bool
    private let excludedApps = Mutex(ExcludedApps.none)

    /// The number of the uninterrupted observation. Each exclusion and each pause begins another.
    private let observation = Mutex(0)
    /// The window that was in front the last time it was not one of this app's. This app's
    /// windows are never recorded, so while it is frontmost the screen still shows whatever
    /// was in use before.
    private let lastFrontWindowID = Mutex<CGWindowID?>(nil)

    init(reader: AccessibilityReader, isScreenLocked: @escaping @Sendable () -> Bool = { SessionStateSource.isScreenLocked }) {
        self.reader = reader
        self.isScreenLocked = isScreenLocked
    }

    func setExcludedApps(_ apps: ExcludedApps) {
        excludedApps.withLock { $0 = apps }
        stopListening()
    }

    func stopListening() {
        observation.withLock { $0 += 1 }
        lastFrontWindowID.withLock { $0 = nil }
    }

    func read() async -> [StateReading] {
        guard !isScreenLocked() else { return [] }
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
        var applications: [pid_t: (bundleID: String, name: String)] = [:]
        // Determine the actual front window first. An excluded one in front does
        // not make the next window in the list the focused window.
        let excluded = excludedApps.withLock { $0 }
        let included = visible.filter { window in
            guard let pid = window[kCGWindowOwnerPID] as? pid_t else { return false }
            let app = Self.application(of: pid, fallbackName: window[kCGWindowOwnerName] as? String, known: &applications)
            return !excluded.isExcluded(app.bundleID)
        }
        let front = Self.front(of: visible.compactMap { window in
            guard let id = window[kCGWindowNumber] as? CGWindowID, let frame = Self.frame(of: window) else { return nil }
            let display = Self.display(of: frame)
            return (id, [display] + (Self.displays(of: frame, besides: display) ?? []))
        }, focused: frontID)
        var readings: [StateReading] = []
        for window in included {
            guard let id = window[kCGWindowNumber] as? CGWindowID, let pid = window[kCGWindowOwnerPID] as? pid_t,
                  let frame = Self.frame(of: window) else { continue }
            let application = Self.application(of: pid, fallbackName: window[kCGWindowOwnerName] as? String, known: &applications)
            let title = (window[kCGWindowName] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let isFront = id == frontID
            let display = Self.display(of: frame)
            var value = WindowValue(
                bundleID: application.bundleID, applicationName: application.name, title: title,
                displayID: display, otherDisplayIDs: Self.displays(of: frame, besides: display),
                frame: [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) },
                isFront: isFront
            )
            if isFront {
                (value.url, value.document) = await content(of: application.bundleID, isAllowed: Permission.isAccessibilityAllowed) { [reader] observation in
                    await reader.windowDocument(of: pid, observation: observation)
                }
            }
            var reading = StateReading(kind: SpanRecord.windowKind, identifier: String(id), value: value, bundleID: application.bundleID)
            reading.frontDisplays = Set(front.filter { $0.value == id }.keys)
            readings.append(reading)
        }
        return readings
    }

    /// The window in front on each display: the one the user works in on the displays it is
    /// on, and on any other the first of `windows`, which are listed front to back. The windows
    /// of excluded apps belong in the list: one in front does not make the next one the window
    /// in front.
    static func front(of windows: [(id: CGWindowID, displays: [CGDirectDisplayID])], focused: CGWindowID?) -> [CGDirectDisplayID: CGWindowID] {
        var front: [CGDirectDisplayID: CGWindowID] = [:]
        for window in windows.filter({ $0.id == focused }) + windows {
            for display in window.displays where front[display] == nil { front[display] = window.id }
        }
        return front
    }

    /// Where a listed window is, unless it is too small to be seen.
    private static func frame(of window: [CFString: Any]) -> CGRect? {
        (window[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }.flatMap { $0.width > 1 && $0.height > 1 ? $0 : nil }
    }

    /// What the front window shows now. Two tabs can have the same title, so the window is
    /// asked at every read, and nothing found before stands for what is not found now.
    /// - Parameter isAllowed: Whether the app may use the Accessibility API.
    func content(
        of bundleID: String, isAllowed: Bool = true, read: (_ observation: Int) async -> Asked<(url: String?, document: String?)>
    ) async -> (url: String?, document: String?) {
        guard isAllowed, !excludedApps.withLock({ $0.isExcluded(bundleID) }) else { return (nil, nil) }
        let asked = observation.withLock { $0 }
        // What was read across an exclusion or a pause is of the observation before it.
        guard case .answered(let found) = await read(asked), observation.withLock({ $0 }) == asked else { return (nil, nil) }
        return found
    }

    /// The app of a process, asked once for each list of windows and kept in `known` for that
    /// list alone: the system gives the number of a process that ended to a new one, so what
    /// an earlier list found of a number can be another app's.
    private static func application(
        of pid: pid_t, fallbackName: String?, known: inout [pid_t: (bundleID: String, name: String)]
    ) -> (bundleID: String, name: String) {
        if let application = known[pid] { return application }
        let running = NSRunningApplication(processIdentifier: pid)
        let bundleID = running?.bundleIdentifier ?? ""
        let application = (bundleID, running?.localizedName ?? fallbackName ?? bundleID)
        known[pid] = application
        return application
    }

    /// The display that holds the middle of a frame given in global display coordinates.
    private static func display(of frame: CGRect) -> CGDirectDisplayID {
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        let found = CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &display, &count) == .success && count > 0
        return found ? display : CGMainDisplayID()
    }

    /// The displays that part of `frame` is on besides `display`, in rising order; `nil` when
    /// there is none. A window lies across displays when they share one Space, and while it
    /// is dragged from one to the next.
    private static func displays(of frame: CGRect, besides display: CGDirectDisplayID) -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetDisplaysWithRect(frame, 0, nil, &count) == .success, count > 1 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetDisplaysWithRect(frame, count, &displays, &count) == .success else { return nil }
        let others = Set(displays.prefix(Int(count))).subtracting([display]).sorted()
        return others.isEmpty ? nil : others
    }
}
