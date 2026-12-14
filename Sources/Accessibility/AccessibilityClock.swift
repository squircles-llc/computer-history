import Dispatch

/// The time that the reader of other apps and its runs go by: every deadline of a question,
/// every timer, and the time from the end of a run to the start of the next. It is one
/// clock, so that no time is over on one clock and not on another, and it is given to the
/// reader, so that a test moves it and waits for no real time.
nonisolated struct AccessibilityClock: Sendable {
    var now: @Sendable () -> DispatchTime
    /// Calls the work at a time or after it, on any thread.
    var after: @Sendable (DispatchTime, @escaping @Sendable () -> Void) -> Void
    /// Waits for a signal, not past a time; whether the signal came.
    var waits: @Sendable (DispatchSemaphore, _ until: DispatchTime) -> Bool

    /// The clock of `DispatchTime`, which stands still while the Mac sleeps: a sleep ends
    /// no run.
    static let real = AccessibilityClock(
        now: { .now() },
        after: { time, work in DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: time, execute: work) },
        waits: { signal, time in signal.wait(timeout: time) == .success }
    )
}
