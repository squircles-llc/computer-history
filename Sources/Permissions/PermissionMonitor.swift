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
///
/// Everything in the app that asks about a permission, or asks the user for one, does so
/// here, so all of it asks the same `PermissionSystem`.
final class PermissionMonitor {
    /// The permissions not given, as last checked.
    private(set) var missing: Set<Permission>
    private let system: PermissionSystem
    private var timer: Timer?
    private var activation: (any NSObjectProtocol)?
    private static let interval: TimeInterval = 2

    init(system: PermissionSystem) {
        self.system = system
        missing = Set(Permission.allCases.filter { system.state($0) != .allowed })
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

    /// Whether the user lets the app have a permission, asked now.
    func state(of permission: Permission) -> PermissionState {
        system.state(permission)
    }

    /// Whether a permission is given, asked now.
    func isGranted(_ permission: Permission) -> Bool {
        system.state(permission) == .allowed
    }

    /// Shows the system's request for the screen, which the system shows only the first
    /// time, and says whether the permission is given.
    func askForScreenRecording() -> Bool {
        system.askForScreenRecording()
    }

    /// Shows the system's request for the microphone when the user has not decided.
    func askForMicrophone() async {
        await system.askForMicrophone()
    }

    /// Asks for a permission not given, or shows the list in System Settings where it is given.
    func request(_ permission: Permission) {
        system.request(permission)
    }

    /// Asks about every permission again, and says so when any changed.
    func check() {
        let now = Set(Permission.allCases.filter { !isGranted($0) })
        guard now != missing else { return }
        missing = now
        NotificationCenter.default.post(name: .permissionsDidChange, object: self)
    }
}
