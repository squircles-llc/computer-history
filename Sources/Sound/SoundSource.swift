/// Where the samples of a track come from: what one app plays, what the Mac plays for no
/// app, one microphone or this app’s own playback.
nonisolated enum SoundSource: Hashable, Sendable {
    /// The processes that work for an app, by its bundle identifier.
    case application(String)
    /// The processes that work for no app.
    case system
    /// A microphone, by the unique identifier of its device.
    case microphone(String)
    /// The recorded sound this app plays (`SoundPlayer`).
    case played

    var track: SoundTrack {
        switch self {
        case .application(let bundleID): .application(bundleID)
        case .system: .system
        case .microphone: .microphone
        case .played: .played
        }
    }
}
