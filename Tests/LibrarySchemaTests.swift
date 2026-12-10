import Foundation
import Testing
@testable import App

/// Which libraries a build opens: its own schema version and older ones, never a newer one.
@Suite(.temporaryFolder)
struct LibrarySchemaTests {
    /// A library migrated by a newer build is refused before anything is written to it, and
    /// the error says why in the words the alert shows.
    @Test func aLibraryFromANewerBuildIsNotOpened() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        let newer = Library.schemaVersion + 1
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try database.execute("CREATE TABLE future (value TEXT); PRAGMA user_version = \(newer)")
        }

        #expect {
            _ = try Library(location: location)
        } throws: { error in
            guard case Library.MigrationError.newerVersion(let found, let known) = error else { return false }
            return found == newer && known == Library.schemaVersion
                && (error as? any LocalizedError)?.recoverySuggestion
                == "The library is from a newer version of Computer History. Install the latest version of Computer History to open it."
        }

        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [newer])
        #expect(try database.query("SELECT name FROM sqlite_master") { $0.text(0) } == ["future"])
        #expect(try database.query("PRAGMA journal_mode") { $0.text(0) } == ["delete"])
    }

    /// A library at this build's own version opens as it is.
    @Test func aLibraryOfThisBuildOpens() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        _ = try Library(location: location)
        _ = try Library(location: location)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [Library.schemaVersion])
    }
}
