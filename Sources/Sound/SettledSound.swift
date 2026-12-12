import Foundation
import Synchronization

/// Up to when the recorded tracks of sound are settled, shared by the recorder that notes it
/// (`SoundRecorder`) and the transcription that waits on it (`SpeechIndexer`): before that
/// moment every file that holds any of it has been begun, and what a track holds there will
/// not change. A file still being written may not be on disk to there yet. While nothing is
/// recorded, every moment is.
nonisolated final class SettledSound: Sendable {
    private struct State {
        var date = Date.distantFuture
        var waiting: [Int64: (until: Date, resume: @Sendable () -> Void)] = [:]
    }

    private let state = Mutex(State())

    var current: Date { state.withLock { $0.date } }

    /// Wakes the reading of a microphone when its reference is settled through the given
    /// time. Check under the lock in case the recorder already advanced during the read.
    func wake(_ id: Int64, at date: Date, resume: @escaping @Sendable () -> Void) {
        let ready = state.withLock { state in
            guard state.date < date else { return true }
            state.waiting[id] = (date, resume)
            return false
        }
        if ready { resume() }
    }

    /// Notes the moment, or `nil` when nothing is recorded.
    func set(_ newDate: Date?) {
        let ready = state.withLock { state in
            state.date = newDate ?? .distantFuture
            let ready = state.waiting.filter { $0.value.until <= state.date }
            for id in ready.keys { state.waiting[id] = nil }
            return ready
        }
        for item in ready.values { item.resume() }
    }
}
