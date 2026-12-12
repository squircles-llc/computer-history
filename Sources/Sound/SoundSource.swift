/// Where the samples of a track come from: the Mac's sound, one microphone, or this app's
/// playback.
nonisolated enum SoundSource: Hashable, Sendable {
    case system
    /// A microphone, by the unique identifier of its device.
    case microphone(String)
    /// The recorded sound this app plays (`SoundPlayer`).
    case played

    var track: SoundTrack {
        switch self {
        case .system: .system
        case .microphone: .microphone
        case .played: .played
        }
    }
}
