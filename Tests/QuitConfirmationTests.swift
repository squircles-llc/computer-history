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

    @Test func onlyAQuitFromTheAppIsAskedAbout() {
        // ⌘Q and the Quit commands come without an event.
        #expect(QuitConfirmation.asks(about: nil))
        // The system quitting every app, the Dock and scripts send the quit event, with or
        // without a reason.
        #expect(!QuitConfirmation.asks(about: Self.quitEvent(reason: nil)))
        for reason in [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown].map({ OSType($0) }) {
            #expect(!QuitConfirmation.asks(about: Self.quitEvent(reason: reason)))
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
        #expect(alert.messageText == "Quit Computer History?")
        #expect(alert.informativeText == "Recording stops until you open it again.")
        #expect(alert.buttons.map(\.title) == ["Keep Recording", "Quit", "Cancel"])
        #expect(alert.buttons.first?.keyEquivalent == "\r")
        #expect(alert.buttons.last?.keyEquivalent == "\u{1b}")
        #expect(QuitConfirmation.choice(for: .alertFirstButtonReturn) == .keepRecording)
        #expect(QuitConfirmation.choice(for: .alertSecondButtonReturn) == .quit)
        #expect(QuitConfirmation.choice(for: .alertThirdButtonReturn) == .cancel)

        guard PreviewImage.directory != nil else { return }
        alert.layout()
        let view = try #require(alert.window.contentView)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(view, appearance: appearance, name: "quit-confirmation-\(name)")
        }
    }
}
