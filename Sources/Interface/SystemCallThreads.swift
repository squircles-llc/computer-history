import Foundation
import Synchronization
import os

/// Runs calls into the system that may never return, each on a thread of its own.
///
/// Asking Launch Services or the icon services about an app reads its bundle, and a bundle on
/// a volume that waits for a question only the user answers (a removable or network volume the
/// app may not open yet) holds the call until it is answered, which can be never. Such a call
/// is made on none of the shared threads ("Calls that wait" in `Architecture.md`) and on no
/// thread that other calls wait behind: each has a thread of its own, at most `width` of them
/// are given time at once, and a call that has not returned after `patience` is left to go on
/// alone while the caller goes on without its answer. Until it returns, nothing more is asked
/// about its group (an app), so a bundle that does not answer holds one thread, not one for
/// every time it is shown.
nonisolated final class SystemCallThreads: Sendable {
    private struct State {
        /// The keys of the calls going on, in time or not.
        var going: Set<String> = []
        /// The groups with a call that has outlasted the patience and not returned.
        var overdue: [String: Int] = [:]
        /// How many calls are being given time now.
        var running = 0
        /// Callers waiting for one of the `width` places.
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let label: String
    private let width: Int
    private let patience: Duration
    private let state = Mutex(State())

    /// For reading another app's bundle where the caller cannot wait for a task (`runWaiting`).
    static let bundleReads = SystemCallThreads(label: "Bundle reads", width: 1, patience: .milliseconds(500))

    init(label: String, width: Int, patience: Duration) {
        self.label = label
        self.width = width
        self.patience = patience
    }

    /// The value of `work`, run on a thread of its own; `nil` without running it when a call
    /// with the same key is going on or a call of the group has outlasted the patience, and
    /// `nil` when it has not returned within the patience. A call that returns after that hands
    /// its value to `late`, on the main actor.
    func run<Value: Sendable>(
        _ key: String, group: String, late: (@MainActor @Sendable (Value) -> Void)? = nil, _ work: @escaping @Sendable () -> Value
    ) async -> Value? {
        let admitted = state.withLock { state in
            guard state.overdue[group] == nil, state.going.insert(key).inserted else { return false }
            return true
        }
        guard admitted else { return nil }
        await takePlace()
        let answered = Answered()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            start(key, group: group, answered: answered, work) { value, inTime in
                if inTime {
                    continuation.resume(returning: value)
                    self.givePlaceBack()
                } else if let late {
                    Task { @MainActor in late(value) }
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + patience.timeInterval) {
                guard self.giveUp(key, group: group, answered: answered) else { return }
                continuation.resume(returning: nil)
                self.givePlaceBack()
            }
        }
    }

    /// The value of `work`, run on a thread of its own while the calling thread waits for it
    /// at most `patience`; `nil` as `run` gives it. For a caller that cannot wait for a task:
    /// it is held up once by an app that does not answer, and not again until it does.
    func runWaiting<Value: Sendable>(_ key: String, group: String, _ work: @escaping @Sendable () -> Value) -> Value? {
        let admitted = state.withLock { state in
            guard state.overdue[group] == nil, state.going.insert(key).inserted else { return false }
            return true
        }
        guard admitted else { return nil }
        let answered = Answered()
        let answer = Answer<Value>()
        let done = DispatchSemaphore(value: 0)
        start(key, group: group, answered: answered, work) { value, inTime in
            guard inTime else { return }
            answer.value.withLock { $0 = value }
            done.signal()
        }
        if done.wait(timeout: .now() + patience.timeInterval) == .success { return answer.value.withLock { $0 } }
        // The answer can come between the wait's end and giving up.
        guard giveUp(key, group: group, answered: answered) else {
            done.wait()
            return answer.value.withLock { $0 }
        }
        return nil
    }

    /// Starts `work` on a thread of its own and hands its value to `answer`, with whether it
    /// came before the call was given up.
    private func start<Value: Sendable>(
        _ key: String, group: String, answered: Answered, _ work: @escaping @Sendable () -> Value,
        answer: @escaping @Sendable (Value, Bool) -> Void
    ) {
        let thread = Thread {
            let value = work()
            let inTime = answered.flag.withLock { answered in
                defer { answered = true }
                return !answered
            }
            self.state.withLock { state in
                state.going.remove(key)
                // Only a call given up was counted as overdue.
                if !inTime, let count = state.overdue[group] { state.overdue[group] = count > 1 ? count - 1 : nil }
            }
            answer(value, inTime)
        }
        thread.name = "\(label) \(key)"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Gives up a call that has not answered, unless it has; whether it was given up.
    private func giveUp(_ key: String, group: String, answered: Answered) -> Bool {
        // Counted as overdue before the caller goes on, so it is not asked again at once.
        let givenUp = answered.flag.withLock { answered in
            guard !answered else { return false }
            answered = true
            state.withLock { $0.overdue[group, default: 0] += 1 }
            return true
        }
        if givenUp {
            Logger(subsystem: "Interface", category: "SystemCallThreads").error("\(self.label, privacy: .public): no answer about \(key, privacy: .public) after \(self.patience, privacy: .public); going on without it")
        }
        return givenUp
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
                    state.waiting.append(continuation)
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
            guard !state.waiting.isEmpty else {
                state.running -= 1
                return nil
            }
            // The place passes to the first waiting, so the count stays.
            return state.waiting.removeFirst()
        }
        next?.resume()
    }
}

/// Whether a call has been answered or given up, whichever came first.
private nonisolated final class Answered: Sendable {
    let flag = Mutex(false)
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
