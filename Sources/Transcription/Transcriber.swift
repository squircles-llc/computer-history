/// Writes down what is said in a stretch of speech. This is the app's own interface to the
/// engine that does it, so the engine can be replaced without changing anything else.
nonisolated protocol Transcriber: Sendable {
    /// What is said in `samples`, mono at `SoundTrack.sampleRate` and no longer than
    /// `TranscriptionWindows.length`. Empty when nothing is said.
    func transcribe(_ samples: [Float]) async throws -> String
}
