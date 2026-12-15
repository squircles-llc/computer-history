import CoreGraphics
import Synchronization

/// Whether the frames captured are saved: the one place that judges it. The end of each
/// transaction of the library is told here from the library itself, so a loss is known before
/// anything that comes after it can be called saved.
nonisolated final class FrameStorage: Sendable {
    private struct Values {
        /// How many times frames were lost. A frame captured after the last loss was captured
        /// at this number.
        var losses = 0
        var isLosing = false
        var reason: StorageFailure?
        /// The last image captured of each display.
        var latest: [CGDirectDisplayID: CaptureSample.Outcome] = [:]
        var told = CapturePipeline.Storage.storing
        var observer: (@Sendable () -> Void)?
    }

    private let values = Mutex(Values())
    private let library: Library

    init(library: Library) {
        self.library = library
    }

    var state: CapturePipeline.Storage { values.withLock { state(of: $0) } }

    private func state(of values: Values) -> CapturePipeline.Storage {
        if values.isLosing { return .notStoring(values.reason) }
        // The frames of a finished movie cannot be read until its row says that it is finished.
        return library.waitingChunks.withLock { $0.failure.map { .notStoring(StorageFailure($0)) } ?? .storing }
    }

    /// Sets who is told that `state` changed. It reads the state itself: a notice can be overtaken.
    func observe(_ observer: @escaping @Sendable () -> Void) {
        values.withLock { $0.observer = observer }
    }

    /// Tells the observer when the state is another than it was told last.
    func tellIfChanged() {
        let observer = values.withLock { values in
            let state = state(of: values)
            defer { values.told = state }
            return state == values.told ? nil : values.observer
        }
        observer?()
    }

    /// An image was captured. Returns what tells it apart from one captured before a later loss.
    func captured(_ sample: CaptureSample) -> Int {
        values.withLock { values in
            values.latest[sample.displayID] = sample.outcome
            return values.losses
        }
    }

    /// Frames could not be stored, or were lost after it. Only an image captured from now on can
    /// show that images are saved again, so one is taken of every display, changed or not. The
    /// display whose frames were lost may be gone.
    func lost(_ error: any Error) {
        values.withLock { values in
            values.losses += 1
            values.isLosing = true
            values.reason = StorageFailure(error) ?? values.reason
            values.latest.values.forEach { $0.fail() }
        }
        tellIfChanged()
    }

    /// A frame captured at `moment` is saved. One captured before the last loss does not show
    /// that what is captured now is saved.
    func saved(capturedAt moment: Int) {
        values.withLock { values in
            guard moment == values.losses else { return }
            values.isLosing = false
            values.reason = nil
        }
        tellIfChanged()
    }
}
