/// What one recorded track of sound holds. Each is recorded apart, to a file of its own,
/// while it holds sound (`SoundRecorder`).
nonisolated enum SoundTrack: Hashable, Sendable {
    /// What one app played: every process that works for it (`ResponsibleApp`), by the app's
    /// bundle identifier.
    case application(String)
    /// What the Mac played for no app: the system's own sounds, and programs that are not
    /// apps and work for none.
    case system
    /// What the microphones in use heard.
    case microphone
    /// What this app played: recorded sound played back, which the Mac's track leaves out.
    /// It is kept so that what the microphone heard of it can be taken out of the microphone
    /// (`EchoCancellation`), and is neither transcribed nor played. Files recorded before it
    /// was kept have no such track: it was silent.
    case played

    /// What the Mac played, every app together: sound recorded before each app had a track
    /// of its own. It is kept, read and played, and never recorded.
    case mixed

    /// The format every track is stored and read in: mono, 32-bit floating point.
    static let sampleRate = 16_000

    /// The name of the track's kind, as the library stores it.
    var kind: String {
        switch self {
        case .application: "application"
        case .system: "system"
        case .microphone: "microphone"
        case .mixed: "mixed"
        case .played: "played"
        }
    }

    /// The app, for an app's track.
    var bundleID: String? {
        if case .application(let bundleID) = self { bundleID } else { nil }
    }

    /// Whether the track holds what the Mac played, as against what it heard.
    var isPlayed: Bool { self != .microphone }

    /// The track of a kind and app as the library stores them; `nil` for a kind this build
    /// does not know.
    init?(kind: String, bundleID: String?) {
        switch kind {
        case "application":
            guard let bundleID else { return nil }
            self = .application(bundleID)
        case "system": self = .system
        case "microphone": self = .microphone
        case "mixed": self = .mixed
        case "played": self = .played
        default: return nil
        }
    }
}
