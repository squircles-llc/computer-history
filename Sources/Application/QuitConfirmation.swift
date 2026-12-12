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

    /// Whether a quit is one to ask about: one the user started. ⌘Q and the app's Quit
    /// commands reach the app as a call, not as an Apple event. Every other quit comes as the
    /// quit event (`aevt/quit`), and is told by the system's own marks on it: the system
    /// logging out, restarting or shutting down gives it a reason (`kAEQuitReason`) and is
    /// never held up; the Dock's Quit is sent by the Dock (`AppleEventSender`) and is the
    /// user's; a quit from any other program, a script or `osascript`, has no one to answer
    /// and never asks. Force Quit sends no event: it ends the process, and nothing can ask.
    /// - Parameter sender: Who sent an event; tests give their own.
    static func asks(about event: NSAppleEventDescriptor?, sender: (NSAppleEventDescriptor) -> AppleEventSender = { AppleEventSender($0) }) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass), event.eventID == AEEventID(kAEQuitApplication) else { return true }
        guard event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) == nil else { return false }
        return sender(event) == .dock
    }

    /// Whether to ask before this quit: the Recording switch is on, so quitting stops what it
    /// records, and the quit is one to ask about.
    static func asks(about event: NSAppleEventDescriptor?, while recording: RecordingState) -> Bool {
        recording.isRecordingEnabled && asks(about: event)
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
