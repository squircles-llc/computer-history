/// Finds where speech is in sound. This is the app's own interface to the voice activity
/// detector, so the detector can be replaced without changing anything else.
nonisolated protocol SpeechFinder: Sendable {
    /// The stretches of `samples` (mono at `SoundTrack.sampleRate`) that hold speech, in
    /// order, as ranges of samples, none longer than `longest` samples.
    func speech(in samples: [Float], longest: Int) async throws -> [Range<Int>]
}
