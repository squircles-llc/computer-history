/// The tracks of a sound file, in the order they are in the file.
nonisolated enum SoundTrack: String, Sendable, CaseIterable {
    /// What the Mac played, without the sound of this app and of excluded apps.
    case system
    /// What the microphones in use heard.
    case microphone

    /// The format both tracks are stored and read in: mono, 32-bit floating point.
    static let sampleRate = 16_000
}
