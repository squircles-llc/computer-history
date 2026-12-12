import Foundation
import os

/// The echo canceller of the installed transcription model (`TranscriptionModel`), for
/// playback: loaded when playback first needs it, and let go of `SpeechIndexer.idleTime` after
/// it was last asked for, as the transcriber's models are.
actor LoadedEchoCanceller {
    private let clock: any Clock<Duration>
    private var directory: URL?
    private var loaded: (any EchoCanceller)?
    /// Whether the models in `directory` could not be loaded: they are not tried again until
    /// the directory is set again.
    private var failed = false
    private static let logger = Logger(subsystem: "Playback", category: "LoadedEchoCanceller")
    /// Counts the times the canceller was asked for, so that only the last schedules its letting go.
    private var generation = 0

    init(clock: any Clock<Duration>) {
        self.clock = clock
    }

    /// Uses the models in `directory`, or none.
    func setDirectory(_ directory: URL?) {
        self.directory = directory
        loaded = nil
        failed = false
    }

    /// The canceller, loaded if it is not; `nil` without the model, or when it cannot be loaded.
    func canceller() -> (any EchoCanceller)? {
        guard let directory, !failed else { return nil }
        if loaded == nil {
            do {
                loaded = try TranscriptionModel.echoCanceller(in: directory)
            } catch {
                failed = true
                Self.logger.error("Could not load the echo canceller: \(error.localizedDescription)")
            }
        }
        generation += 1
        let asked = generation
        Task { [weak self, clock] in
            try? await clock.sleep(for: SpeechIndexer.idleTime)
            await self?.letGo(ifLastAsked: asked)
        }
        return loaded
    }

    private func letGo(ifLastAsked asked: Int) {
        if asked == generation { loaded = nil }
    }
}
