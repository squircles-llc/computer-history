/// A source of what the app records that the user can turn off on its own, while the rest
/// records. Each has a switch in Settings and a preference (`Preferences.records`).
nonisolated enum RecordingSwitch: String, CaseIterable, Sendable {
    /// Pictures of the screen.
    case screen
    /// The text of the window in front and what is selected in it.
    case windowText
    /// What is typed.
    case typedText
    /// What is copied.
    case clipboard
    /// What plays on this Mac.
    case nowPlaying
    /// What macOS reports of the user's devices, read from its store.
    case reportedActivity

    /// The reason of the `unavailable` span of a source while it is turned off.
    static let turnedOffReason = "turnedOff"

    /// The identifier of the `unavailable` span the log keeps while the source is off.
    var logIdentifier: String {
        switch self {
        case .screen: Permission.screenRecording.identifier
        case .windowText: WindowContentSource.kind
        case .typedText: InputEventRecorder.typedTextKind
        case .clipboard: InputEventRecorder.clipboardKind
        case .nowPlaying: NowPlayingSource.identifier
        case .reportedActivity: rawValue
        }
    }

    /// A local pause does not stop other devices from reporting, and a report of
    /// this Mac's media can arrive long after the pause.
    static let imported: Set<RecordingSwitch> = [.reportedActivity, .nowPlaying]

    /// The kind of the events the source records, for a source of events.
    var eventKind: String? {
        switch self {
        case .typedText: InputEventRecorder.typedTextKind
        case .clipboard: InputEventRecorder.clipboardKind
        case .screen, .windowText, .nowPlaying, .reportedActivity: nil
        }
    }
}
