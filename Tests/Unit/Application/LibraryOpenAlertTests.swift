import AppKit
import Testing
@testable import App

/// The alert when the library cannot be opened: recording has stopped, and a remedy for each
/// cause the error says.
@MainActor @Suite struct LibraryOpenAlertTests {
    @Test func eachCauseHasItsRemedy() {
        let name = LocalizedText.appName
        let folder = URL(filePath: "/Library Folder", directoryHint: .isDirectory)
        let storage = SystemSettingsNames.storage ?? SystemSettingsNames.systemSettings
        let full = LibraryOpenAlert(SQLiteError(code: 13, message: "database or disk is full"), folder: folder)
        #expect(full.message == "\(name) has stopped recording because it can’t open its library.")
        #expect(full.informativeText == "There isn’t enough storage on this Mac. Free up space, then open \(name) again.")
        #expect(full.make().buttons.map(\.title) == ["Quit", "Open \(storage)…"])

        let damaged = LibraryOpenAlert(SQLiteError(code: 26, message: "file is not a database"), folder: folder)
        #expect(damaged.remedy == .folder)
        #expect(damaged.informativeText.hasPrefix("The library is damaged."))
        #expect(damaged.make().buttons.map(\.title) == ["Quit", "Show in Finder"])

        let locked = LibraryOpenAlert(CocoaError(.fileWriteNoPermission), folder: folder)
        #expect(locked.remedy == .folder)
        // The Finder's own advice follows, with the folder's name where the Finder puts it.
        #expect(locked.informativeText == "\(name) doesn’t have permission to use the library’s folder. You may be able to change your permission settings. Select “Library Folder”, choose File > Get Info, and then check the Sharing & Permissions section.")

        // A cause with the app's own words keeps them, with nothing to open.
        let newer = LibraryOpenAlert(Library.MigrationError.unknownMigrations(["later"]), folder: folder)
        #expect(newer.informativeText == "The library is from a newer version of \(name). Install the latest version of \(name) to open it.")
        #expect(newer.remedy == nil && newer.make().buttons.map(\.title) == ["Quit"])
        let held = LibraryOpenAlert(LibraryLock.Failure.held, folder: folder)
        #expect(held.informativeText.hasPrefix("The library is open in another copy of \(name)."))
    }

    /// The Finder's advice is the Finder's in every language it has, with a place for the
    /// item's name.
    @Test func theFinderAdviceIsTheFinders() throws {
        for language in ["en", "de", "he", "zh-Hans"] {
            let advice = try #require(SystemString.lookUp(SystemString.finderPermissionAdvice, language: language), "\(language)")
            #expect(advice.contains("^0"))
        }
        #expect(SystemString.showInFinder.text == "Show in Finder")
        #expect(SystemString.lookUp(SystemString.showInFinder.source, language: "ar") == "إظهار في فايندر")
    }
}
