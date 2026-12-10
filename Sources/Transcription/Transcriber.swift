/// Transcribes what is said in a window of sound, and when. This is the app's own interface
/// to the engine that does it, so the engine can be replaced without changing anything else.
nonisolated protocol Transcriber: Sendable {
    /// What is said in `samples`, mono at `SoundTrack.sampleRate` and no longer than
    /// `TranscriptionWindows.length`, with the time of its words. The text is empty when
    /// nothing is said.
    func transcribe(_ samples: [Float]) async throws -> Transcript
}
