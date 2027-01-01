import Foundation
import Synchronization
import os

/// Runs calls into the system that may never return, each on a thread of its own.
///
/// Asking Launch Services or the icon services about an app reads its bundle, and a bundle on
/// a volume that does not answer (a removable or network volume whose access the system
/// checks) holds the call until it answers, which can be an hour or never. Such a call is
/// made on none of the shared threads ("Calls that wait" in `Architecture.md`) and on no
/// thread that other calls wait behind: each has a thread of its own, and at most `width` of
/// them are given time at once.
///
/// Callers that ask the same question (`key`) while it is being answered share the one call
/// and its answer; each waits at most `patience` and then goes on without it. A call that
/// outlasts the patience is overdue: it is left to go on alone, and while it is, a caller of
/// its group (an app) gets no answer at once, so a bundle that does not answer holds one
/// thread, not one for every time it is asked about. When an overdue call returns, every
/// caller that went on without it is handed the answer through its `late`.
nonisolated final class SystemCallThreads: Sendable {
    /// For reading another app's bundle where the caller cannot wait for a task (`runWaiting`).
    static let bundleReads = SystemCallThreads(label: "Bundle reads", width: .max, patience: .milliseconds(500))

    /// One question being answered, and who waits for its answer. Its fields are guarded by
    /// the lock of `state`.
    private final class Call: @unchecked Sendable {
        let group: String
        var isOverdue = false
        var holdsPlace = false
        var waiters: [UUID: (Any) -> Void] = [:]
        var late: [(Any) -> Void] = []
        /// The answer, once the call returned: a caller can come to wait after it.
        var answer: Any?

        init(group: String) {
            self.group = group
        }
    }

    private struct State {
        var calls: [String: Call] = [:]
        /// The number of overdue calls of each group.
        var overdue: [String: Int] = [:]
        /// How many calls are being given time now.
        var running = 0
        /// Calls waiting for one of the `width` places.
        var queued: [CheckedContinuation<Void, Never>] = []
    }

    private let label: String
    private let width: Int
    private let patience: Duration
    private let state = Mutex(State())
    /// Where the patience of `run`'s callers is kept.
    private let timers: DispatchQueue

    init(label: String, width: Int, patience: Duration) {
        self.label = label
        self.width = width
        self.patience = patience
        timers = DispatchQueue(label: "\(label) patience", qos: .userInitiated)
    }

    /// The value of `work`, run on a thread of its own or shared with a caller that asked the
    /// same; `nil` when it has not returned within the patience, and at once while a call of
    /// the group is overdue. A call that returns after that hands its value to `late`, on the
    /// main actor.
    func run<Value: Sendable>(
        _ key: String, group: String, late: (@MainActor @Sendable (Value) -> Void)? = nil, _ work: @escaping @Sendable () -> Value
    ) async -> Value? {
        var handler: (@Sendable (Value) -> Void)?
        if let late {
            handler = { value in Task { @MainActor in late(value) } }
        }
        guard let (call, isNew) = join(key, group: group, late: handler) else { return nil }
        if isNew {
            await takePlace()
            let overdue = state.withLock { _ in
                call.holdsPlace = !call.isOverdue
                return call.isOverdue
            }
            // Every caller went on while it waited for a place; it is asked when one is free.
            if overdue { givePlaceBack() }
            start(key, call: call, work)
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            wait(on: call, key: key, late: handler) { continuation.resume(returning: $0) }
        }
    }

    /// `run` for a caller that cannot wait for a task: the calling thread waits for the answer
    /// at most the patience. `late` is called on the thread of the call.
    func runWaiting<Value: Sendable>(
        _ key: String, group: String, late: (@Sendable (Value) -> Void)? = nil, _ work: @escaping @Sendable () -> Value
    ) -> Value? {
        guard let (call, isNew) = join(key, group: group, late: late) else { return nil }
        if isNew { start(key, call: call, work) }
        let answer = Answer<Value>()
        let done = DispatchSemaphore(value: 0)
        let id = UUID()
        if case .answered(let value) = register(id, on: call, resume: { (value: Value?) in
            answer.value.withLock { $0 = value }
            done.signal()
        }) { return value }
        // The calling thread ends its own wait: a timer could get no thread when every shared
        // thread is held, and the caller would wait for as long as the call.
        if done.wait(timeout: .now() + patience.timeInterval) == .timedOut {
            if giveUp(id, on: call, key: key, late: late) { return nil }
            // The answer came as the patience ended, and is being handed over.
            done.wait()
        }
        return answer.value.withLock { $0 }
    }

    /// The call answering `key`, and whether it is to be started; `nil` while the group is
    /// overdue, after `late` was added to the overdue call of `key` if there is one.
    private func join<Value: Sendable>(_ key: String, group: String, late: (@Sendable (Value) -> Void)?) -> (Call, Bool)? {
        state.withLock { state in
            if let call = state.calls[key] {
                guard call.isOverdue else { return (call, false) }
                if let late { call.late.append { late($0 as! Value) } }
                return nil
            }
            guard state.overdue[group] == nil else { return nil }
            let call = Call(group: group)
            state.calls[key] = call
            return (call, true)
        }
    }

    /// Has `resume` called once: with the answer, or with `nil` after the patience. A caller
    /// given up on is handed a late answer through `late`.
    private func wait<Value: Sendable>(
        on call: Call, key: String, late: (@Sendable (Value) -> Void)?, resume: @escaping @Sendable (Value?) -> Void
    ) {
        let id = UUID()
        if case .answered(let value) = register(id, on: call, resume: resume) {
            resume(value)
            return
        }
        // On a queue of its own, not a shared one: the shared threads may all be held by calls
        // that wait, and the timer would then wait with them. At the caller's priority, as the
        // caller is woken from here when no answer came.
        timers.asyncAfter(deadline: .now() + patience.timeInterval, qos: DispatchQoS(qosClass: Self.callerPriority, relativePriority: 0), flags: .enforceQoS) {
            if self.giveUp(id, on: call, key: key, late: late) { resume(nil) }
        }
    }

    private enum Registration<Value> {
        case answered(Value?)
        case waiting
    }

    /// The answer if the call has returned; otherwise adds `resume` as a waiter named `id`.
    private func register<Value: Sendable>(_ id: UUID, on call: Call, resume: @escaping @Sendable (Value?) -> Void) -> Registration<Value> {
        let answer = state.withLock { _ -> Any? in
            if call.answer == nil { call.waiters[id] = { resume($0 as? Value) } }
            return call.answer
        }
        // Tested apart from its value: the answer may itself be `nil`.
        guard let answer else { return .waiting }
        return .answered(answer as? Value)
    }

    /// Takes the waiter `id` off the call, which becomes overdue; `false` when the answer came
    /// first, and the waiter has it.
    private func giveUp<Value: Sendable>(_ id: UUID, on call: Call, key: String, late: (@Sendable (Value) -> Void)?) -> Bool {
        let (givenUp, first, place) = state.withLock { state -> (Bool, Bool, Bool) in
            guard call.waiters.removeValue(forKey: id) != nil else { return (false, false, false) }
            if let late { call.late.append { late($0 as! Value) } }
            guard !call.isOverdue else { return (true, false, false) }
            // Counted as overdue before the caller goes on, so its group is not asked again at
            // once.
            call.isOverdue = true
            state.overdue[call.group, default: 0] += 1
            defer { call.holdsPlace = false }
            return (true, true, call.holdsPlace)
        }
        guard givenUp else { return false }
        if first {
            Logger(subsystem: "Interface", category: "SystemCallThreads").error(
                "\(self.label, privacy: .public): no answer about \(key, privacy: .public) after \(self.patience, privacy: .public); going on without it"
            )
        }
        if place { givePlaceBack() }
        return true
    }

    private func start<Value: Sendable>(_ key: String, call: Call, _ work: @escaping @Sendable () -> Value) {
        let thread = Thread {
            let value = work()
            let (waiters, late, place) = self.state.withLock { state in
                state.calls[key] = nil
                call.answer = .some(value as Any)
                if call.isOverdue, let count = state.overdue[call.group] { state.overdue[call.group] = count > 1 ? count - 1 : nil }
                defer {
                    call.waiters = [:]
                    call.late = []
                    call.holdsPlace = false
                }
                return (Array(call.waiters.values), call.late, call.holdsPlace)
            }
            if place { self.givePlaceBack() }
            for waiter in waiters { waiter(value) }
            for handler in late { handler(value) }
        }
        thread.name = "\(label) \(key)"
        // At the priority of the caller that asked first, which may wait for it: a main thread
        // that waits for a call is not held back by a thread of a lower priority. A later
        // caller of a higher priority waits at most the patience.
        thread.qualityOfService = Self.callerPriority == .userInteractive ? .userInteractive : .userInitiated
        thread.start()
    }

    /// The priority of the calling thread, at least user initiated.
    private static var callerPriority: DispatchQoS.QoSClass {
        DispatchQoS.QoSClass(rawValue: qos_class_self()) == .userInteractive ? .userInteractive : .userInitiated
    }

    private func takePlace() async {
        let free = state.withLock { state in
            guard state.running < width else { return false }
            state.running += 1
            return true
        }
        guard !free else { return }
        await withCheckedContinuation { continuation in
            let now = state.withLock { state in
                // A place given back between the two locks.
                guard state.running < width else {
                    state.queued.append(continuation)
                    return false
                }
                state.running += 1
                return true
            }
            if now { continuation.resume() }
        }
    }

    private func givePlaceBack() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.queued.isEmpty else {
                state.running -= 1
                return nil
            }
            // The place passes to the first waiting, so the count stays.
            return state.queued.removeFirst()
        }
        next?.resume()
    }
}

private nonisolated final class Answer<Value: Sendable>: Sendable {
    let value = Mutex<Value?>(nil)
}

private extension Duration {
    nonisolated var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
