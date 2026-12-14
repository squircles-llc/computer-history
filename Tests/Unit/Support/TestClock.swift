import Foundation
import os

/// A clock whose time passes only when a test moves it, so that whether a time limit is
/// reached does not depend on how busy the Mac is.
nonisolated final class TestClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        fileprivate var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: Int
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var nextID = 0
        var sleepers: [Sleeper] = []
        /// Whether nothing is woken until the time is advanced (`pass`).
        var wakesNothing = false
        /// Calls to `advance(by:)` that wait for something to sleep until a moment they reach.
        var advances: [(until: Instant, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var now: Instant { state.withLock { $0.now } }
    /// The time moved on since the clock was made, in seconds: the host's clock of a test,
    /// as `CACurrentMediaTime` is the Mac's.
    var hostTime: TimeInterval { state.withLock { $0.now.offset / .seconds(1) } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = state.withLock { state in
            defer { state.nextID += 1 }
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Outcome { case cancelled, due, sleeping([CheckedContinuation<Void, Never>]) }
                let outcome = state.withLock { state -> Outcome in
                    // Checked under the lock the cancellation handler takes, so that a
                    // cancellation is seen whether it came before or after this point.
                    if Task.isCancelled { return .cancelled }
                    if deadline <= state.now, !state.wakesNothing { return .due }
                    state.sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    let reached = state.advances.filter { deadline <= $0.until }
                    state.advances.removeAll { deadline <= $0.until }
                    return .sleeping(reached.map(\.continuation))
                }
                switch outcome {
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .due: continuation.resume()
                case .sleeping(let advances): advances.forEach { $0.resume() }
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state in
                defer { state.sleepers.removeAll { $0.id == id } }
                return state.sleepers.first { $0.id == id }
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Waits until something sleeps until a moment within `duration` from now, then moves
    /// the time on by `duration`, waking everything due by then.
    func advance(by duration: Duration) async {
        let until = state.withLock { $0.now.advanced(by: duration) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let isSleeping = state.withLock { state in
                if state.sleepers.contains(where: { $0.deadline <= until }) { return true }
                state.advances.append((until, continuation))
                return false
            }
            if isSleeping { continuation.resume() }
        }
        advance(to: until)
    }

    /// Moves the time on and wakes nothing: what sleeps goes on sleeping, and what
    /// begins to sleep after this sleeps too, also until a moment that has passed, until
    /// the time is advanced. For a test that shows that a deadline which is read holds
    /// without the task that sleeps until it, whenever that task starts.
    func pass(_ duration: Duration) {
        state.withLock { state in
            state.now = state.now.advanced(by: duration)
            state.wakesNothing = true
        }
    }

    /// Move the clock without waiting for a sleeper, for a deadline checked by a caller
    /// that takes its own turns.
    func advance(to until: Instant) {
        let due = state.withLock { state in
            state.wakesNothing = false
            state.now = until
            defer { state.sleepers.removeAll { $0.deadline <= until } }
            return state.sleepers.filter { $0.deadline <= until }
        }
        due.forEach { $0.continuation.resume() }
    }
}
