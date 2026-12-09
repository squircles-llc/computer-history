/// Where the samples of a track come from: the Mac's sound, or one microphone.
nonisolated enum SoundSource: Hashable, Sendable {
    case system
    /// A microphone, by the unique identifier of its device.
    case microphone(String)

    var track: SoundTrack {
        switch self {
        case .system: .system
        case .microphone: .microphone
        }
    }
}
