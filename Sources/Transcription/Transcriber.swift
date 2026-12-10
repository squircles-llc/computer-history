/// Transcribes what is said in a window of sound, and when. This is the app's own interface
/// to the engine that does it, so the engine can be replaced without changing anything else.
nonisolated protocol Transcriber: Sendable {
    /// What is said in `samples`, mono at `SoundTrack.sampleRate` and no longer than
    /// `TranscriptionWindows.length`, with the time of its words. The text is empty when
    /// nothing is said. At `temperature` 0 each piece of the text is the one the model finds
    /// likeliest; above 0 each is drawn among the likely ones, more freely the higher it is,
    /// the same way each time for the same samples.
    func transcribe(_ samples: [Float], temperature: Float) async throws -> Transcript
}
