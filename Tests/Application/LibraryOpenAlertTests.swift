import AppKit
import Testing
@testable import App

/// The alert when the library cannot be opened: recording has stopped, and a remedy for each
/// cause the error says.
@MainActor @Suite struct LibraryOpenAlertTests {
    @Test func eachCauseHasItsRemedy() {
        let name = LocalizedText.appName
        let storage = SystemSettingsNames.storage ?? SystemSettingsNames.systemSettings
        let full = LibraryOpenAlert(SQLiteError(code: 13, message: "database or disk is full"))
        #expect(full.message == "\(name) has stopped recording because it can’t open its library.")
        #expect(full.informativeText == "There isn’t enough storage on this Mac. Free up space, then open \(name) again.")
        #expect(full.make().buttons.map(\.title) == ["Quit", "Open \(storage)…"])

        let damaged = LibraryOpenAlert(SQLiteError(code: 26, message: "file is not a database"))
        #expect(damaged.remedy == .folder)
        #expect(damaged.informativeText.hasPrefix("The library is damaged."))
        #expect(damaged.make().buttons.map(\.title) == ["Quit", "Show in Finder"])

        let locked = LibraryOpenAlert(CocoaError(.fileWriteNoPermission))
        #expect(locked.remedy == .folder)
        #expect(locked.informativeText.hasPrefix("\(name) doesn’t have permission to use the library’s folder."))

        // A cause with the app's own words keeps them, with nothing to open.
        let newer = LibraryOpenAlert(Library.MigrationError.newerVersion(found: 2, known: 1))
        #expect(newer.informativeText == "The library is from a newer version of \(name). Install the latest version of \(name) to open it.")
        #expect(newer.remedy == nil && newer.make().buttons.map(\.title) == ["Quit"])
        let held = LibraryOpenAlert(LibraryLock.Failure.held)
        #expect(held.informativeText.hasPrefix("The library is open in another copy of \(name)."))
    }
}
