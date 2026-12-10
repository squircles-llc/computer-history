import Foundation

/// Has the frames that wait in the library done, their text read and their pictures found,
/// at times the system chooses.
///
/// Frames wait when they were skipped because capture outran the indexers, or when their
/// work failed while the Mac was busy. The system's scheduler of background activities
/// (`NSBackgroundActivityScheduler`) picks when to start, and asks the work to stop when
/// conditions change (the Mac gets busy, goes on battery, enters Low Power Mode or gets
/// hot); the work then waits for the system to start it again. Once started, it goes on
/// until no frame waits, giving way to frames just captured (`FrameWorkQueue`).
final class WaitingFrameWork {
    /// About how often the system is asked to start the work. Frames wait only after
    /// capture outran the indexers, so the work is short except after a long busy time.
    private static let interval: TimeInterval = 600

    private let scheduler: NSBackgroundActivityScheduler

    /// - Parameter pictureIndexer: The picture indexer at the time the work starts, if
    ///   the picture models are installed.
    init(textIndexer: TextIndexer, pictureIndexer: @escaping @MainActor @Sendable () -> PictureIndexer?) {
        scheduler = NSBackgroundActivityScheduler(identifier: (Bundle.main.bundleIdentifier ?? "") + ".waiting-frames")
        scheduler.repeats = true
        scheduler.interval = Self.interval
        let deferral = Deferral(scheduler: scheduler)
        scheduler.schedule { completion in
            Task {
                let shouldDefer: @Sendable () -> Bool = { deferral.shouldDefer }
                let isTextDone = await textIndexer.readWaitingFrames(shouldDefer: shouldDefer)
                let arePicturesDone = await pictureIndexer()?.lookAtWaitingFrames(shouldDefer: shouldDefer) ?? true
                completion(isTextDone && arePicturesDone ? .finished : .deferred)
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
