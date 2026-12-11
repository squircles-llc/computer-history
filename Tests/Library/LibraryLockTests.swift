import Foundation
import Testing
@testable import App

/// A library's folder has one open library at a time.
@Suite(.temporaryFolder)
struct LibraryLockTests {
    @Test(.timeLimit(.minutes(1))) func aSecondLibraryIsRefusedUntilTheFirstIsClosed() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibraryLockTests-\(UUID().uuidString)"))
        do {
            let library = try Library(location: location, commitInterval: nil)
            #expect(throws: LibraryLock.Failure.self) { try Library(location: location, commitInterval: nil) }
            // The refusal took nothing from the first, and a program that only reads is not held off.
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: .now))
            #expect(try SQLiteDatabase(url: location.databaseURL).query("SELECT COUNT(*) FROM chunk") { $0.integer(0) } == [1])
            // A library of another folder is not concerned.
            _ = try Library(location: LibraryLocation(directory: location.directory.appending(path: "Other")), commitInterval: nil)
            // Closed, it gives the folder up at once, while it is still there.
            try await library.close()
            _ = try Library(location: location, commitInterval: nil)
            withExtendedLifetime(library) {}
        }
        let library = try Library(location: location, commitInterval: nil)
        #expect(try await library.entryCount(after: 0) == 0)
        #expect(try SQLiteDatabase(url: location.databaseURL).query("SELECT COUNT(*) FROM chunk") { $0.integer(0) } == [1])
    }

    @Test func theLockIsOfTheFolder() throws {
        let directory = TemporaryFolder.current.appending(path: "LibraryLockTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var lock: LibraryLock? = try LibraryLock(directory: directory)
        #expect(throws: LibraryLock.Failure.self) { try LibraryLock(directory: directory) }
        #expect(lock != nil)
        lock = nil
        _ = try LibraryLock(directory: directory)
        // A folder that is not there cannot be taken.
        #expect(throws: POSIXError.self) { try LibraryLock(directory: directory.appending(path: "Missing")) }
    }
}
