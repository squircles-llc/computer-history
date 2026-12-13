import AppKit
import os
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

/// Only the wait is bounded. A system function may ignore cancellation, so
/// leave at most one outstanding call per permission until it actually returns.
private final class PermissionPreflight {
    private let system: PermissionSystem
    private let limit: TimeLimit.Bound
    private var running: Set<Permission> = []
    private var waits: [Permission: Task<PermissionState?, Never>] = [:]
    private let logger = Logger(subsystem: "Permissions", category: "Preflight")

    init(system: PermissionSystem, limit: TimeLimit.Bound) {
        self.system = system
        self.limit = limit
    }

    func read(_ permissions: [Permission] = Permission.allCases) async -> [Permission: PermissionState] {
        // A click that arrived during another check needs an answer taken
        // after the click. Concurrent waiters can then share that new check.
        let earlier = permissions.compactMap { waits[$0] }
        for pending in earlier { _ = await pending.value }
        let tasks = permissions.map { permission in (permission, check(permission)) }
        var answers: [Permission: PermissionState] = [:]
        for (permission, task) in tasks { answers[permission] = await task.value }
        return answers
    }

    private func check(_ permission: Permission) -> Task<PermissionState?, Never> {
        if let wait = waits[permission] { return wait }
        guard !running.contains(permission) else { return Task { nil } }
        let wait = Task<PermissionState?, Never> {
            defer { waits[permission] = nil }
            do {
                return try await limit.run { [self] in try await readSystem(permission) }
            } catch {
                logger.error("Permission service did not answer for \(permission.identifier, privacy: .public)")
                return nil
            }
        }
        waits[permission] = wait
        return wait
    }

    private func readSystem(_ permission: Permission) async throws -> PermissionState {
        try Task.checkCancellation()
        running.insert(permission)
        defer { running.remove(permission) }
        return await system.state(permission)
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
    private let preflight: PermissionPreflight
    private var unavailable: Set<Permission> = []
    private var checks: [Int: Task<Void, Never>] = [:]
    private var nextCheck = 0
    private var published: [Permission: Int] = [:]
    private var requests: [Permission: Task<PermissionState, Never>] = [:]
    private var timer: Timer?
    private var areSettingsOpen = false
    /// How often the timer asks now.
    private(set) var checkInterval: TimeInterval = PermissionMonitor.interval
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    static let interval: TimeInterval = 60
    static let intervalWhileSettingsAreOpen: TimeInterval = 2
    /// System Settings, where the user gives and takes away permissions.
    nonisolated static let settingsBundleID = "com.apple.systempreferences"

    /// - Parameter workspace: Where the workspace announces the apps that launch and quit.
    init(
        system: PermissionSystem, workspace: NotificationCenter,
        limit: TimeLimit.Bound = .init(duration: .seconds(2), clock: ContinuousClock())
    ) async {
        self.system = system
        let preflight = PermissionPreflight(system: system, limit: limit)
        self.preflight = preflight
        let asked = await preflight.read()
        states = PermissionStates(asked)
        unavailable = Set(Permission.allCases).subtracting(asked.keys)
        missing = Set(Permission.allCases.filter { asked[$0]?.isGranted != true })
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

    /// Recheck while the caller still wants the source. A source turned off during a
    /// preflight cancels its task and should not leave a request on the user's screen.
    @discardableResult
    func ask(_ permission: Permission) async -> PermissionState {
        if let request = requests[permission] { return await request.value }
        await check(permission).value
        guard !unavailable.contains(permission) else { return .notDecided }
        return await promptIfNeeded(permission)
    }

    /// A simultaneous request for the same permission shares the prompt and its answer.
    private func promptIfNeeded(_ permission: Permission) async -> PermissionState {
        if let request = requests[permission] { return await request.value }
        guard !Task.isCancelled, state(of: permission) == .notDecided else { return state(of: permission) }
        let request = Task {
            defer { requests[permission] = nil }
            await system.ask(permission)
            await check(permission).value
            return state(of: permission)
        }
        requests[permission] = request
        return await request.value
    }

    /// The system may have stopped offering a request since the row was drawn.
    func allow(_ permission: Permission) async {
        await check(permission).value
        guard !unavailable.contains(permission) else { return }
        for step in permission.steps(in: state(of: permission)) {
            switch step {
            case .ask: _ = await promptIfNeeded(permission)
            case .openSettings: system.openSettings(permission)
            }
        }
    }

    /// A source's action waits only on the permissions it needs. A slower check that
    /// started earlier cannot undo an answer the monitor already published.
    @discardableResult
    func check(_ permission: Permission? = nil) -> Task<Void, Never> {
        check(permissions: permission.map { [$0] } ?? Permission.allCases, then: {})
    }

    @discardableResult
    func check(permissions: [Permission], then action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        nextCheck += 1
        let number = nextCheck
        let task = Task {
            let asked = await preflight.read(permissions)
            var updated = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, state(of: $0)) })
            for permission in permissions where number > published[permission, default: 0] {
                published[permission] = number
                if let answer = asked[permission] {
                    updated[permission] = answer
                    unavailable.remove(permission)
                } else {
                    // Do not act on a stale grant, open Settings or show a request.
                    unavailable.insert(permission)
                    updated[permission] = .notDecided
                }
            }
            if states.set(updated) {
                missing = Set(updated.filter { !$0.value.isGranted }.keys)
                NotificationCenter.default.post(name: .permissionsDidChange, object: self)
            }
            checks[number] = nil
            if asked.count == permissions.count, unavailable.isDisjoint(with: permissions) { action() }
        }
        checks[number] = task
        return task
    }

    /// Wait for checks and requests already made, including the reading after a prompt.
    func settle() async {
        let pending = Array(requests.values)
        for check in checks.values { await check.value }
        for request in pending { _ = await request.value }
    }

    /// A timer tick has no new information to add while a check is in progress.
    func checkIfIdle() {
        if checks.isEmpty { check() }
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
            MainActor.assumeIsolated { self?.checkIfIdle() }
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
