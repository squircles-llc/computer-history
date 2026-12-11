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

    /// The alert, with the buttons in the order the choices are listed: the default first.
    static func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Quit Computer History?"
        alert.informativeText = "Recording stops until you open it again."
        for title in ["Keep Recording", "Quit", "Cancel"] { alert.addButton(withTitle: title) }
        // Cancel is chosen with Escape, as in every alert; the system gives it that key
        // by its title.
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
