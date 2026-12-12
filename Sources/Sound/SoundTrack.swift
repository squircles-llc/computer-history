/// The tracks of a sound file, in the order they are in the file.
nonisolated enum SoundTrack: String, Sendable, CaseIterable {
    /// What the Mac played, without the sound of this app and of excluded apps.
    case system
    /// What the microphones in use heard.
    case microphone
    /// What this app played: recorded sound played back, which the Mac's track leaves out.
    /// It is kept so that what the microphone heard of it can be taken out of the microphone
    /// (`EchoCancellation`), and is neither transcribed nor played. Files recorded before it
    /// was kept have no such track: it was silent.
    case played

    /// The tracks transcribed, the Mac's first.
    static let transcribed: [SoundTrack] = [.system, .microphone]

    /// The format the tracks are stored and read in: mono, 32-bit floating point.
    static let sampleRate = 16_000
}
