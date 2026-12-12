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

    /// The source's name: its row in the app's menu, and a source that was not recorded in a
    /// moment's info.
    var name: String {
        switch self {
        case .screen: String(localized: "Screen", comment: "A source of recording: the screen. A row of the app's menu that turns it on and off, and in a moment's info a source that was not recorded at a moment.")
        case .windowText: String(localized: "Window Text", comment: "A source of recording: the text of the window in front and what is selected in it. A row of the app's menu that turns it on and off, the name of its pane in Settings, and in a moment's info a source that was not recorded at a moment.")
        case .typedText: String(localized: "recording.source.typedText", defaultValue: "Typed Text", comment: "A source of recording: what the user typed. A row of the app's menu that turns it on and off, and in a moment's info a source that was not recorded at a moment.")
        case .clipboard: String(localized: "Clipboard", comment: "A source of recording: what the user copied. A row of the app's menu that turns it on and off, and in a moment's info a source that was not recorded at a moment.")
        case .nowPlaying: String(localized: "recording.source.nowPlaying", defaultValue: "Now Playing", comment: "A source of recording: what plays on the Mac, by the name macOS gives it in Control Center. A row of the app's menu that turns it on and off, and in a moment's info a source that was not recorded or read for a stretch.")
        case .reportedActivity: String(localized: "recording.source.otherDevices", defaultValue: "Other Devices", comment: "A source of recording: the activity macOS reports from the user's other devices. A row of the app's menu that turns its import on and off, and in a moment's info a source that was not read for a stretch.")
        }
    }

    /// The source's symbol, wherever its name is shown with one: each a symbol with layers, so
    /// that it is drawn with them (`LayeredSymbol`).
    var symbolName: String {
        switch self {
        case .screen: "display"
        case .windowText: "text.viewfinder"
        case .typedText: "character.cursor.ibeam"
        case .clipboard: "list.clipboard"
        case .nowPlaying: "play.circle"
        case .reportedActivity: "laptopcomputer.and.iphone"
        }
    }

    /// The kind of the events the source records, for a source of events.
    var eventKind: String? {
        switch self {
        case .typedText: InputEventRecorder.typedTextKind
        case .clipboard: InputEventRecorder.clipboardKind
        case .screen, .windowText, .nowPlaying, .reportedActivity: nil
        }
    }
}
