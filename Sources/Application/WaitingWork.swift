import Foundation

/// Has the catch-up work done, at times the system chooses: the frames whose text or pictures
/// wait, the passages that wait for a vector, and the windows of sound that wait to be
/// transcribed.
///
/// Work waits when it was skipped because capture outran the indexers, when it failed while
/// the Mac was busy, and when new models or new code make what is stored again: then all of
/// the library waits, hours of work. It is apart from the live work on what was just
/// recorded, which search needs soon and which runs at utility priority as it comes.
///
/// Catch-up gives way to everything else in two ways, both the system's. The system's
/// scheduler of background activities (`NSBackgroundActivityScheduler`) picks when to start,
/// and asks the work to stop when conditions change (the Mac goes on battery, enters Low
/// Power Mode or gets hot); the work asks between two items and then waits for the system to
/// start it again. And the work runs at background priority: the system gives it the
/// processor only when nothing else wants it, on the efficiency cores, and holds back its
/// reads and writes behind those of other work. Once started, it goes on until nothing waits,
/// giving way to what was just captured (`FrameWorkQueue`) and recorded.
final class WaitingWork {
    /// Does one kind of work that waits until none is left, or until it is asked to stop
    /// (`shouldDefer`); returns whether none is left.
    typealias Work = @Sendable (_ shouldDefer: @escaping @Sendable () -> Bool) async -> Bool

    /// About how often the system is asked to start the work. Most times nothing waits, or
    /// the few frames that capture passed over.
    private static let interval: TimeInterval = 600

    private let scheduler: NSBackgroundActivityScheduler

    init(_ works: [Work]) {
        scheduler = NSBackgroundActivityScheduler(identifier: (Bundle.main.bundleIdentifier ?? "") + ".waiting-work")
        scheduler.repeats = true
        scheduler.interval = Self.interval
        let deferral = Deferral(scheduler: scheduler)
        scheduler.schedule { completion in
            Task(priority: .background) {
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
