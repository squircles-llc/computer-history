/// Writes down what is said in a stretch of speech. This is the app's own interface to the
/// engine that does it, so the engine can be replaced without changing anything else.
nonisolated protocol Transcriber: Sendable {
    /// What is said in `samples`, mono at `SoundTrack.sampleRate` and no longer than
    /// `TranscriptionModel.longestStretch`. Empty when nothing is said.
    /// - Parameter avoidingRepetition: Decode so that the same words cannot follow each
    ///   other in a loop. For a second try at a stretch whose first text repeated itself.
    func transcribe(_ samples: [Float], avoidingRepetition: Bool) async throws -> String
}
