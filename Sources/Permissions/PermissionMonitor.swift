import AppKit
import Synchronization

extension Notification.Name {
    /// Posted by `PermissionMonitor` when a permission was given or taken away.
    static let permissionsDidChange = Notification.Name("PermissionMonitor.permissionsDidChange")
}

/// What the user lets the app have, as the monitor last asked, for the parts of the app
/// that are not on the main actor.
nonisolated final class PermissionStates: Sendable {
    private let states: Mutex<[Permission: PermissionState]>

    fileprivate init(_ states: [Permission: PermissionState]) {
        self.states = Mutex(states)
    }

    func state(of permission: Permission) -> PermissionState {
        states.withLock { $0[permission] ?? .notDecided }
    }

    func isGranted(_ permission: Permission) -> Bool {
        state(of: permission).isGranted
    }

    /// Stores what was asked just now and returns whether it differs from what was known.
    fileprivate func set(_ new: [Permission: PermissionState]) -> Bool {
        states.withLock { states in
            defer { states = new }
            return states != new
        }
    }
}

/// Notices when the user gives or takes away a permission while the app runs, so that
/// what depends on it starts or stops without a relaunch, and the interface says what
/// is missing.
///
/// The system announces neither change, and asking is not free: each question about the
/// screen, the microphone or the Mac's sound is a message to the system's permission
/// service, which answers in about 2 ms of processor time of its own. So the monitor is the
/// only part of the app that asks, everything else reads what it last heard (`states`), and
/// it asks when the answer can have changed: when the app becomes active, after the app
/// itself had the user asked, every `intervalWhileSettingsAreOpen` while System Settings
/// runs, since that is where the user gives and takes away permissions, and every
/// `interval` otherwise, for a change made some other way (a management profile, a
/// command).
final class PermissionMonitor {
    /// What the user lets the app have, as last asked.
    nonisolated let states: PermissionStates
    /// The permissions not given, as last asked.
    private(set) var missing: Set<Permission>
    private let system: PermissionSystem
    private var timer: Timer?
    private var areSettingsOpen = false
    private var checkActions: [@MainActor () -> Void] = []
    /// How often the timer asks now.
    private(set) var checkInterval: TimeInterval = PermissionMonitor.interval
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    static let interval: TimeInterval = 60
    static let intervalWhileSettingsAreOpen: TimeInterval = 2
    /// System Settings, where the user gives and takes away permissions.
    nonisolated static let settingsBundleID = "com.apple.systempreferences"

    /// - Parameter workspace: Where the workspace announces the apps that launch and quit.
    init(system: PermissionSystem, workspace: NotificationCenter) {
        self.system = system
        let asked = Self.ask(system)
        states = PermissionStates(asked)
        missing = Set(asked.filter { !$0.value.isGranted }.keys)
        schedule()
        observe(.default, NSApplication.didBecomeActiveNotification) { $0.check() }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observe(workspace, name) { $0.settingsMayHaveOpenedOrClosed() }
        }
    }

    isolated deinit {
        timer?.invalidate()
        for observer in observers { observer.center.removeObserver(observer.token) }
    }

    /// Whether the user lets the app have a permission, as last asked.
    func state(of permission: Permission) -> PermissionState {
        states.state(of: permission)
    }

    /// Whether a permission is given, as last asked.
    func isGranted(_ permission: Permission) -> Bool {
        states.isGranted(permission)
    }

    /// Shows the system's request for a permission the user has not decided, as last
    /// asked, and says what the user lets the app have then. The requests of the screen and
    /// of Accessibility are shown without waiting, so for them this is what holds while the
    /// request is up.
    @discardableResult
    func ask(_ permission: Permission) async -> PermissionState {
        if state(of: permission) == .notDecided {
            await system.ask(permission)
            check()
        }
        return state(of: permission)
    }

    /// Allows a permission: the system's request while the system still shows one, and
    /// otherwise the list in System Settings where it is given (`Permission.steps(in:)`).
    /// For a permission given, the list is where it is taken away.
    func allow(_ permission: Permission) {
        // What was last asked can be a minute old; the user acts on what holds now.
        check()
        for step in permission.steps(in: state(of: permission)) {
            switch step {
            case .ask:
                Task {
                    await system.ask(permission)
                    check()
                }
            case .openSettings:
                system.openSettings(permission)
            }
        }
    }

    /// Shows the system's request to let the app control another app, by its process, and
    /// waits for the answer.
    func askToControl(_ processID: pid_t) async {
        await system.askToControl(processID)
    }

    /// Opens the list in System Settings where the user lets the app control other apps.
    func openControlSettings() { system.openControlSettings() }

    /// Opens the pane of System Settings that holds the lists of permissions, where one
    /// that is given is taken away.
    func openPrivacySettings() { system.openSettings(nil) }

    /// What is done each time the permissions are asked about: for a permission the system
    /// gives no state of while the app runs, such as Automation's for each app.
    func whenChecked(_ action: @escaping @MainActor () -> Void) {
        checkActions.append(action)
    }

    /// Asks about every permission again, and says so when any changed.
    func check() {
        checkActions.forEach { $0() }
        let asked = Self.ask(system)
        guard states.set(asked) else { return }
        missing = Set(asked.filter { !$0.value.isGranted }.keys)
        NotificationCenter.default.post(name: .permissionsDidChange, object: self)
    }

    private static func ask(_ system: PermissionSystem) -> [Permission: PermissionState] {
        Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, system.state($0)) })
    }

    /// An app launched or quit. When it was System Settings, what the user changed just
    /// before quitting it is asked about at once, and the timer follows.
    private func settingsMayHaveOpenedOrClosed() {
        let isOpen = system.isSettingsOpen()
        guard isOpen != areSettingsOpen else { return }
        check()
        schedule()
    }

    /// Sets the timer by whether System Settings runs.
    private func schedule() {
        areSettingsOpen = system.isSettingsOpen()
        checkInterval = areSettingsOpen ? Self.intervalWhileSettingsAreOpen : Self.interval
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer?.tolerance = checkInterval / 2
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, action: @escaping @MainActor (PermissionMonitor) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self)
            }
        }
        observers.append((center, token))
    }
}
