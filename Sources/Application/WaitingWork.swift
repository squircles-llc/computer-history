import Foundation
import Synchronization

/// Has the work that waits in the library done, at times the system chooses: the frames
/// whose text or pictures wait, the entries that wait for a vector, and the windows of
/// sound that wait to be transcribed.
///
/// Work waits when capture outran the indexers, when it failed while the Mac was busy, and
/// when new models or new code make what is stored again: then all of the library waits,
/// hours of work. What was just recorded is indexed as it comes, at the same priority, and
/// comes first.
///
/// The work gives way to everything else in two ways, both the system's. The system's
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
    static let interval: TimeInterval = 600

    private let scheduler: NSBackgroundActivityScheduler

    init(_ works: [Work]) {
        scheduler = NSBackgroundActivityScheduler(identifier: (Bundle.main.bundleIdentifier ?? "") + ".waiting-work")
        scheduler.repeats = true
        scheduler.interval = Self.interval
        let asked = UncheckedScheduler(scheduler: scheduler)
        scheduler.schedule { completion in
            // The system may be asked only between here and the completion.
            let deferral = Deferral { asked.shouldDefer }
            Task(priority: .background) {
                var isDone = true
                for work in works {
                    isDone = await work { deferral.shouldDefer } && isDone
                }
                deferral.end()
                completion(isDone ? .finished : .deferred)
            }
        }
    }

    /// The scheduler is meant to be asked from the work's own threads while it runs.
    private nonisolated struct UncheckedScheduler: @unchecked Sendable {
        let scheduler: NSBackgroundActivityScheduler
        var shouldDefer: Bool { scheduler.shouldDefer }
    }

    /// Whether the system asks the work of one run to stop.
    ///
    /// The scheduler may be asked only while the run goes on, and raises an exception
    /// otherwise. Work that was given up, or that goes on a little after it has answered,
    /// can still ask after the run has ended: it is told to stop, and the scheduler is not asked.
    nonisolated final class Deferral: Sendable {
        private let ask: @Sendable () -> Bool
        private let isOpen = Mutex(true)

        init(ask: @escaping @Sendable () -> Bool) {
            self.ask = ask
        }

        /// Asked under the lock, so that the run cannot end between the check and the question.
        var shouldDefer: Bool { isOpen.withLock { $0 ? ask() : true } }

        /// The run has ended: from here on the scheduler is not asked.
        func end() { isOpen.withLock { $0 = false } }
    }
}
