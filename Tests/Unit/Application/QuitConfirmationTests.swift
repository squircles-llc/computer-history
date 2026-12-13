import AppKit
import Testing
@testable import App

/// The question before quitting. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite struct QuitConfirmationTests {
    private static func quitEvent(reason: OSType?) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        if let reason {
            event.setAttribute(NSAppleEventDescriptor(enumCode: reason), forKeyword: AEKeyword(kAEQuitReason))
        }
        return event
    }

    /// Every quit the user starts is asked about: ⌘Q, the Quit commands and the Dock's Quit.
    /// The system's quits, to log out, restart or shut down, and a quit from any other
    /// program, a script included, are not.
    @Test func onlyAQuitTheUserStartsIsAskedAbout() {
        // ⌘Q and the Quit commands come without an event.
        #expect(QuitConfirmation.asks(about: nil, recordingIsEnabled: true))
        #expect(!QuitConfirmation.asks(about: nil, recordingIsEnabled: false))
        // The Dock's Quit is the quit event sent by the Dock.
        #expect(QuitConfirmation.asks(about: Self.quitEvent(reason: nil)) { _ in .dock })
        // A script, `osascript` or another program sends the same event, from itself; a sender
        // that cannot be told is not taken for the user.
        #expect(!QuitConfirmation.asks(about: Self.quitEvent(reason: nil)) { _ in .other })
        #expect(!QuitConfirmation.asks(about: Self.quitEvent(reason: nil)) { _ in .unknown })
        // A quit with no known sender must proceed even when recording is enabled.
        #expect(!QuitConfirmation.asks(about: Self.quitEvent(reason: nil), recordingIsEnabled: true))
        // The system's quits carry a reason, whoever sends them.
        for reason in [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown].map({ OSType($0) }) {
            #expect(!QuitConfirmation.asks(about: Self.quitEvent(reason: reason)) { _ in .dock })
        }
        // An event that is not a quit, such as one a menu command runs inside, still asks.
        let other = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        #expect(QuitConfirmation.asks(about: other))
    }

    @Test func theAlertAsksAndOffersToKeepRecording() throws {
        let alert = QuitConfirmation.makeAlert()
        #expect(alert.messageText == "Quit \(LocalizedText.appName)?")
        #expect(alert.informativeText == "Recording stops until you open it again.")
        #expect(alert.buttons.map(\.title) == ["Keep Recording", "Quit", "Cancel"])
        #expect(alert.buttons.first?.keyEquivalent == "\r")
        #expect(alert.buttons.last?.keyEquivalent == "\u{1b}")
        #expect(QuitConfirmation.choice(for: .alertFirstButtonReturn) == .keepRecording)
        #expect(QuitConfirmation.choice(for: .alertSecondButtonReturn) == .quit)
        #expect(QuitConfirmation.choice(for: .alertThirdButtonReturn) == .cancel)

        guard PreviewImage.directory != nil else { return }
        alert.layout()
        // The default button is filled with the accent color only in a window with the look
        // of the key window. The alert's content is moved into a window that says it has
        // that look, without being shown, so that nothing comes on screen and no other app
        // loses focus.
        let view = try #require(alert.window.contentView)
        let window = KeyPreviewWindow(contentRect: alert.window.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = view
        window.defaultButtonCell = alert.buttons.first?.cell as? NSButtonCell
        defer { window.contentView = nil }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(view, appearance: appearance, name: "quit-confirmation-\(name)")
        }
    }
}

/// A window that says it is the key window, so that a preview shows an alert as the user
/// sees it.
private final class KeyPreviewWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    // What AppKit asks when it draws a control in the look of the key window.
    @objc func hasKeyAppearance() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
}
