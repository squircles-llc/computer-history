import CryptoKit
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

    /// A new library's file can give back the pages that deleted rows leave free.
    @Test func aNewLibraryCanGiveBackSpace() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        _ = try Library(location: location)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA auto_vacuum") { $0.integer(0) } == [2])
    }

    /// A library made before its file could give back space takes that mode when it is opened,
    /// gives back what was free, and keeps every row.
    @Test func aLibraryOfAnEarlierFileGivesBackItsFreeSpace() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        _ = try Library(location: location)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try database.execute("PRAGMA auto_vacuum = NONE; VACUUM")
            try Self.insertPassages(1_000, into: database)
            try database.execute("DELETE FROM passage WHERE id > 10")
            #expect(try database.query("PRAGMA auto_vacuum") { $0.integer(0) } == [0])
            #expect(try Self.freePages(of: database) > 100)
        }

        _ = try Library(location: location)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA auto_vacuum") { $0.integer(0) } == [2])
        #expect(try Self.freePages(of: database) == 0)
        #expect(try database.query("SELECT count(*) FROM passage") { $0.integer(0) } == [10])
        #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [Library.schemaVersion])
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
    }

    /// Deleting old recordings gives their space back to the disk, not only to the library.
    @Test(.timeLimit(.minutes(1))) func deletingRecordingsGivesBackTheirSpace() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let database = try SQLiteDatabase(url: location.databaseURL)
        // Passages that no reading holds are what a deletion leaves behind it.
        try Self.insertPassages(1_000, into: database)
        let pagesBefore = try database.query("PRAGMA page_count") { $0.integer(0) }.first ?? 0

        try await library.purge(before: Date())

        #expect(try Self.freePages(of: database) == 0)
        #expect(try database.query("SELECT count(*) FROM passage") { $0.integer(0) } == [0])
        let pagesAfter = try database.query("PRAGMA page_count") { $0.integer(0) }.first ?? 0
        #expect(pagesAfter < pagesBefore / 4)
    }

    private static func insertPassages(_ count: Int, into database: SQLiteDatabase) throws {
        try database.transaction {
            for index in 0..<count {
                let text = String(repeating: "passage \(index) ", count: 150)
                try database.run("INSERT INTO passage (hash, text) VALUES (?, ?)", Data(SHA256.hash(data: Data(text.utf8))), text)
            }
        }
    }

    private static func freePages(of database: SQLiteDatabase) throws -> Int64 {
        try database.query("PRAGMA freelist_count") { $0.integer(0) }.first ?? -1
    }
}
