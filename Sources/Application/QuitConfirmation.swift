import AppKit

/// The question asked before quitting stops recording, when the user quits from the app.
enum QuitConfirmation {
    enum Choice: Equatable {
        /// Stay open and recording, with the timeline closed.
        case keepRecording
        case quit
        /// Stay open as it was.
        case cancel
    }

    /// Whether a quit is one to ask about: one the user chose in this app, with ⌘Q or a
    /// Quit command, which reaches the app as a call and not as an Apple event. A quit
    /// another program asks for comes as an Apple event and is not held up: the system's,
    /// to log out, restart or shut down, which no app may delay, the Dock's, and a
    /// script's, which has no one to answer.
    static func asks(about event: NSAppleEventDescriptor?) -> Bool {
        guard let event else { return true }
        return !(event.eventClass == AEEventClass(kCoreEventClass) && event.eventID == AEEventID(kAEQuitApplication))
    }

    /// Whether to ask before this quit: something is recorded, the screen, sound or the
    /// activity log, which quitting stops, and the quit is one to ask about.
    static func asks(about event: NSAppleEventDescriptor?, while recording: RecordingState) -> Bool {
        recording.recordsAnything && asks(about: event)
    }

    /// The alert, with the buttons in the order the choices are listed: the default first.
    static func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Quit \(LocalizedText.appName)?", comment: "The question asked when the user quits the app while it records. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
        alert.informativeText = String(localized: "Recording stops until you open it again.", comment: "Under the question asked when the user quits the app.")
        alert.addButton(withTitle: String(localized: "Keep Recording", comment: "The default button of the question asked when the user quits: the app stays open and records."))
        alert.addButton(withTitle: String(localized: "Quit", comment: "A button or a command that quits the app."))
        // Cancel is chosen with Escape, as in every alert. AppKit gives that key to a button
        // by its English title, so it is given here, whatever the language.
        alert.addButton(withTitle: SystemString.cancel.text).keyEquivalent = "\u{1b}"
        return alert
    }

    static func choice(for response: NSApplication.ModalResponse) -> Choice {
        switch response {
        case .alertFirstButtonReturn: .keepRecording
        case .alertSecondButtonReturn: .quit
        default: .cancel
        }
    }

    /// Asks, and says what was chosen.
    static func ask(through foreground: Foreground) -> Choice {
        choice(for: foreground.runModal(makeAlert()))
    }
}
