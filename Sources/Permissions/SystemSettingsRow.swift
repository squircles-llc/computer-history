import AppKit
import OSLog

/// A row of a pane of System Settings that leads to a list no link opens. On macOS 27.3
/// System Settings shows a link to the Full Disk Access list only as Privacy & Security
/// with the list's row in view. The row is then pressed for the user through the
/// accessibility process, as a click on it does, so that the list opens. Without the
/// Accessibility permission nothing is pressed and nothing is asked for: the user is at the
/// row and clicks it.
enum SystemSettingsRow {
    private static let logger = Logger(subsystem: "llc.squircles.computer-history", category: "SystemSettingsRow")

    /// How long the row is looked for after the link was given to System Settings, which
    /// may have to start first; how often; and for how long after a press the row is
    /// looked for again: a press that comes before System Settings has followed the link
    /// is undone when it follows it.
    private static let limit: Duration = .seconds(8)
    private static let interval: Duration = .milliseconds(200)
    private static let settling: Duration = .milliseconds(1500)

    /// Opens `link`, then presses the row named `name` of the page it shows: the name in the
    /// language System Settings shows itself in (`SystemSettingsNames`), which is not the
    /// app's when the user gave either app a language of its own.
    static func open(_ link: URL, pressing name: String?, through reader: AccessibilityReader) {
        NSWorkspace.shared.open(link, configuration: NSWorkspace.OpenConfiguration()) { application, _ in
            guard let name, let process = application?.processIdentifier, Permission.isAccessibilityAllowed else { return }
            Task { await press(name, of: process, through: reader) }
        }
    }

    private static func press(_ name: String, of process: pid_t, through reader: AccessibilityReader) async {
        let clock = ContinuousClock()
        let end = clock.now + limit
        var pressed: ContinuousClock.Instant?
        while clock.now < end {
            if await reader.press(button: name, of: process) {
                pressed = clock.now
            } else if let pressed, clock.now - pressed >= settling {
                return
            }
            try? await clock.sleep(for: interval)
        }
        // A row not found is a name the system no longer shows: the user is left on the page
        // with the row, and the log says so.
        if pressed == nil { logger.fault("The row \(name, privacy: .public) of System Settings was not found, so its list was not opened.") }
    }
}
