import Foundation

/// Has the work that waits in the library done, at times the system chooses: the frames whose
/// text or pictures wait, and the windows of sound that wait to be transcribed.
///
/// Work waits when it was skipped because capture outran the indexers, or when it failed while
/// the Mac was busy. The system's scheduler of background activities
/// (`NSBackgroundActivityScheduler`) picks when to start, and asks the work to stop when
/// conditions change (the Mac gets busy, goes on battery, enters Low Power Mode or gets hot);
/// the work then waits for the system to start it again. Once started, it goes on until
/// nothing waits, giving way to what was just captured (`FrameWorkQueue`) and recorded.
final class WaitingWork {
    /// Does one kind of work that waits until none is left, or until it is asked to stop
    /// (`shouldDefer`); returns whether none is left.
    typealias Work = @Sendable (_ shouldDefer: @escaping @Sendable () -> Bool) async -> Bool

    /// About how often the system is asked to start the work. Work waits only after capture
    /// outran the indexers or the Mac was busy, so it is short except after a long busy time.
    private static let interval: TimeInterval = 600

    private let scheduler: NSBackgroundActivityScheduler

    init(_ works: [Work]) {
        scheduler = NSBackgroundActivityScheduler(identifier: (Bundle.main.bundleIdentifier ?? "") + ".waiting-work")
        scheduler.repeats = true
        scheduler.interval = Self.interval
        let deferral = Deferral(scheduler: scheduler)
        scheduler.schedule { completion in
            Task {
                let shouldDefer: @Sendable () -> Bool = { deferral.shouldDefer }
                var isDone = true
                for work in works {
                    isDone = await work(shouldDefer) && isDone
                }
                completion(isDone ? .finished : .deferred)
            }
        }
    }

    /// Whether the system asks the work to stop. The scheduler is meant to be asked this
    /// from the work's own threads while it runs.
    private nonisolated struct Deferral: @unchecked Sendable {
        let scheduler: NSBackgroundActivityScheduler
        var shouldDefer: Bool { scheduler.shouldDefer }
    }
}
