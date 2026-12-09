import AppKit

extension Notification.Name {
    /// Posted by `PermissionMonitor` when a permission was given or taken away.
    static let permissionsDidChange = Notification.Name("PermissionMonitor.permissionsDidChange")
}

/// Notices when the user gives or takes away a permission while the app runs, so that
/// what depends on it starts or stops without a relaunch, and the interface says what
/// is missing. The system announces neither change, so the permissions are asked about
/// every few seconds, and at once when the app becomes active (after the user comes back
/// from System Settings, say).
final class PermissionMonitor {
    /// The permissions not given, as last checked.
    private(set) var missing: Set<Permission>
    private let isGranted: (Permission) -> Bool
    private var timer: Timer?
    private var activation: (any NSObjectProtocol)?
    private static let interval: TimeInterval = 2

    /// - Parameter isGranted: How to ask about a permission; tests give their own.
    init(isGranted: @escaping (Permission) -> Bool = \.isGranted) {
        self.isGranted = isGranted
        missing = Set(Permission.allCases.filter { !isGranted($0) })
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer?.tolerance = Self.interval / 2
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    isolated deinit {
        timer?.invalidate()
        activation.map(NotificationCenter.default.removeObserver)
    }

    /// Asks about every permission again, and says so when any changed.
    func check() {
        let now = Set(Permission.allCases.filter { !isGranted($0) })
        guard now != missing else { return }
        missing = now
        NotificationCenter.default.post(name: .permissionsDidChange, object: self)
    }
}
