import Foundation
import Synchronization
import Testing
@testable import App

extension AccessibilityReader {
    /// A reader that starts no process and asks nothing.
    static var none: AccessibilityReader {
        AccessibilityReader(launch: Launch { throw CocoaError(.featureUnsupported) }) { false }
    }
}

/// A time for the reader of other apps that passes only when a test moves it, so that
/// whether a question's time is over, or the time to the next start of the process, does
/// not depend on how busy the Mac is. While a test does not move it, no time is over.
///
/// What waits for a time that the test never brings would wait for ever, and a test that
/// waits for it would hold the whole run. So what has waited for `TestWait.limit` of real
/// time is called, as if its time had come, and an issue is recorded: the test ends, and fails.
nonisolated final class TestAccessibilityClock: Sendable {
    private struct Timer {
        let id: Int
        let time: DispatchTime
        let work: @Sendable () -> Void
    }

    private struct State {
        var now = DispatchTime(uptimeNanoseconds: 1_000_000_000_000)
        var nextID = 0
        var timers: [Timer] = []
    }

    private let state = Mutex(State())

    var now: DispatchTime { state.withLock { $0.now } }

    /// As many things wait for a time that has not come: every question that waits for
    /// its answer, every run for the start of its process, and every wait. What asks for
    /// a time asks in its own call, so this shows at once whether a call began to wait.
    var waiting: Int { state.withLock { $0.timers.count } }

    /// The clock to give the reader or a run.
    var clock: AccessibilityClock {
        AccessibilityClock(
            now: { [self] in now },
            after: { [self] time, work in _ = add(time, work) },
            waits: { [self] signal, time in
                // The signal of the time comes when the test brings the time, and at the
                // latest when the limit of every wait of a test is over.
                let id = add(time) { signal.signal() }
                signal.wait()
                // The time was over if its own signal was given.
                return state.withLock { state in
                    guard let index = state.timers.firstIndex(where: { $0.id == id }) else { return false }
                    state.timers.remove(at: index)
                    return true
                }
            }
        )
    }

    /// Moves the time on and calls, on this thread and in the order of their times, what
    /// waited for a time up to the new one. Each is called at its own time, so what it
    /// counts from there counts from that time.
    func advance(to time: DispatchTime) {
        while true {
            let due = state.withLock { state -> Timer? in
                let next = state.timers.filter { $0.time <= time }.min { ($0.time, $0.id) < ($1.time, $1.id) }
                guard let next else {
                    state.now = max(state.now, time)
                    return nil
                }
                state.timers.removeAll { $0.id == next.id }
                state.now = max(state.now, next.time)
                return next
            }
            guard let due else { return }
            due.work()
        }
    }

    func advance(by interval: DispatchTimeInterval) {
        advance(to: now + interval)
    }

    /// Whether the work waits; a work whose time has come is called at once, on another thread.
    private func add(_ time: DispatchTime, _ work: @escaping @Sendable () -> Void) -> Int {
        let (id, isDue) = state.withLock { state in
            state.nextID += 1
            let isDue = time <= state.now
            if !isDue { state.timers.append(Timer(id: state.nextID, time: time, work: work)) }
            return (state.nextID, isDue)
        }
        if isDue {
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        } else {
            let limit = DispatchTimeInterval.seconds(Int(TestWait.limit.components.seconds))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit) { [weak self] in self?.letGo(id) }
        }
        return id
    }

    /// Calls what still waits for its time when the limit of a wait is over, and records that.
    private func letGo(_ id: Int) {
        let timer = state.withLock { state -> Timer? in
            guard let index = state.timers.firstIndex(where: { $0.id == id }) else { return nil }
            return state.timers.remove(at: index)
        }
        guard let timer else { return }
        Issue.record("The test did not bring a time on its clock within \(TestWait.limit) of real time. What waited for that time is let go, so that the test ends.")
        timer.work()
    }
}
