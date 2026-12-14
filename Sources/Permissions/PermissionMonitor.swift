import AppKit
import os
import Synchronization

extension Notification.Name {
    /// A preflight is taking longer than expected or can be checked again.
    static let permissionCheckDidChange = Notification.Name("PermissionMonitor.permissionCheckDidChange")
    /// Posted when the app learns of a permission decision or it changes.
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
        states.withLock { $0[permission] ?? .unknown }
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
    private enum Call {
        case reading(Task<PermissionState, Never>)
        case overdue
    }

    private var calls: [Permission: Call] = [:]
    private let logger = Logger(subsystem: "Permissions", category: "Preflight")
    var onTimeout: (() -> Void)?
    var onReturn: ((Permission) -> Void)?

    init(system: PermissionSystem, limit: TimeLimit.Bound) {
        self.system = system
        self.limit = limit
    }

    func isOverdue(_ permission: Permission) -> Bool {
        if case .overdue = calls[permission] { return true }
        return false
    }

    func read(_ permissions: [Permission]) async -> [Permission: PermissionState] {
        // A click needs an answer taken after the click. Concurrent waiters
        // can share the next check, but never a call already past its deadline.
        let earlier = permissions.compactMap { permission -> Task<PermissionState, Never>? in
            if case .reading(let task) = calls[permission] { return task }
            return nil
        }
        for pending in earlier { _ = await pending.value }
        let tasks = permissions.map { ($0, check($0)) }
        var answers: [Permission: PermissionState] = [:]
        for (permission, task) in tasks { answers[permission] = await task.value }
        return answers
    }

    private func check(_ permission: Permission) -> Task<PermissionState, Never> {
        switch calls[permission] {
        case .reading(let task): return task
        case .overdue: return Task { .unknown }
        case nil: break
        }
        let task = Task<PermissionState, Never> {
            await withCheckedContinuation { answer in
                Task { await self.readSystem(permission, answering: answer) }
            }
        }
        calls[permission] = .reading(task)
        return task
    }

    /// Start the call and decide which result arrived first on the same actor.
    /// Waiting to reach this actor does not count against the service. The
    /// system itself runs the blocking parts of a read on its own queue.
    private func readSystem(_ permission: Permission, answering answer: CheckedContinuation<PermissionState, Never>) async {
        let deadline = Task {
            do { try await limit.clock.sleep(for: limit.duration) } catch { return }
            guard !Task.isCancelled else { return }
            calls[permission] = .overdue
            logger.error("Still waiting for the permission service to answer for \(permission.identifier, privacy: .public)")
            answer.resume(returning: .unknown)
            onTimeout?()
        }
        let state = await system.state(permission)
        deadline.cancel()
        if case .overdue = calls.removeValue(forKey: permission) {
            // A delayed answer may already be stale. Ask again, without repeating
            // the click or the prompt that was waiting for the first answer.
            logger.notice("Permission service responding again for \(permission.identifier, privacy: .public)")
            onReturn?(permission)
        } else {
            answer.resume(returning: state)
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
    private let preflight: PermissionPreflight
    private var checks: [Int: Task<Void, Never>] = [:]
    private var nextCheck = 0
    private var published: [Permission: Int] = [:]
    private var requests: [Permission: Task<PermissionState, Never>] = [:]
    /// The clock that the ticks and the limit of a check are counted on.
    private let clock: any Clock<Duration>
    /// Asks again and again, each time after `checkInterval`.
    private var ticks: Task<Void, Never>?
    private var areSettingsOpen = false
    /// The time between two ticks now.
    private(set) var checkInterval: TimeInterval = PermissionMonitor.interval
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    static let interval: TimeInterval = 60
    static let intervalWhileSettingsAreOpen: TimeInterval = 2
    /// System Settings, where the user gives and takes away permissions.
    nonisolated static let settingsBundleID = "com.apple.systempreferences"

    /// - Parameters:
    ///   - workspace: Where the workspace announces the apps that launch and quit.
    ///   - clock: The clock that every time of the monitor is counted on: the time between
    ///     two ticks and the limit of a check. A test gives one that it moves itself.
    ///   - limit: How long a check waits for the system's answer.
    init(system: PermissionSystem, workspace: NotificationCenter, clock: any Clock<Duration>, limit: Duration = .seconds(2)) async {
        self.system = system
        self.clock = clock
        let preflight = PermissionPreflight(system: system, limit: .init(duration: limit, clock: clock))
        self.preflight = preflight
        states = PermissionStates([:])
        missing = []
        preflight.onTimeout = { [weak self] in self?.announceCheck() }
        preflight.onReturn = { [weak self] permission in
            guard let self else { return }
            let check = check(permission)
            Task { [weak self] in
                await check.value
                self?.announceCheck()
            }
        }
        await check().value
        schedule()
        observe(.default, NSApplication.didBecomeActiveNotification) { $0.check() }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observe(workspace, name) { $0.settingsMayHaveOpenedOrClosed() }
        }
    }

    private func announceCheck() {
        NotificationCenter.default.post(name: .permissionCheckDidChange, object: self)
    }

    func isChecking(_ permission: Permission) -> Bool {
        preflight.isOverdue(permission) || state(of: permission) == .unknown
    }

    isolated deinit {
        ticks?.cancel()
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
        guard await hasFreshAnswer(permission) else { return state(of: permission) }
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
        guard await hasFreshAnswer(permission) else { return }
        for step in permission.steps(in: state(of: permission)) {
            switch step {
            case .ask: _ = await promptIfNeeded(permission)
            case .openSettings: system.openSettings(permission)
            }
        }
    }

    private func hasFreshAnswer(_ permission: Permission) async -> Bool {
        var answered = false
        await check(permissions: [permission]) { answered = true }.value
        return answered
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
                // A timeout says nothing about an existing decision. It cannot
                // withdraw a grant, grant access or cause a new request.
                if let answer = asked[permission], answer != .unknown { updated[permission] = answer }
            }
            if states.set(updated) {
                missing = Set(updated.filter { $0.value != .unknown && !$0.value.isGranted }.keys)
                NotificationCenter.default.post(name: .permissionsDidChange, object: self)
            }
            checks[number] = nil
            if permissions.allSatisfy({ asked[$0] != .unknown && !isChecking($0) }) { action() }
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

    /// A tick has no new information to add while a check is in progress.
    func checkIfIdle() {
        if checks.isEmpty { check() }
    }

    /// An app launched or quit. When it was System Settings, what the user changed just
    /// before quitting it is asked about at once, and the ticks follow.
    private func settingsMayHaveOpenedOrClosed() {
        let isOpen = system.isSettingsOpen()
        guard isOpen != areSettingsOpen else { return }
        check()
        schedule()
    }

    /// Sets the time between two ticks by whether System Settings runs, and counts it from now.
    private func schedule() {
        areSettingsOpen = system.isSettingsOpen()
        checkInterval = areSettingsOpen ? Self.intervalWhileSettingsAreOpen : Self.interval
        ticks?.cancel()
        let interval = Duration.seconds(checkInterval)
        ticks = Task { [weak self, clock] in
            while true {
                do { try await clock.sleep(for: interval, tolerance: interval / 2) } catch { return }
                guard !Task.isCancelled else { return }
                self?.checkIfIdle()
            }
        }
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
