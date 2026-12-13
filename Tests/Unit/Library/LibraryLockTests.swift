import Foundation
import Testing
@testable import App

/// A library's folder has one open library at a time.
@Suite(.temporaryFolder)
struct LibraryLockTests {
    @MainActor @Test(.timeLimit(.minutes(1))) func launchOpensOffTheMainThreadAndCanRetryAfterTheLockIsReleased() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibraryLockTests-\(UUID().uuidString)"))
        let device: @Sendable () -> DeviceIdentity = {
            #expect(!Thread.isMainThread)
            return DeviceIdentity(identifier: "TEST", model: "Test1,1")
        }
        let library = try await Library.open(at: { location }, device: device)
        await #expect(throws: LibraryLock.Failure.self) {
            try await Library.open(at: { location }, device: device)
        }
        try await library.close()
        let another = try await Library.open(at: { location }, device: device)
        try await another.close()
    }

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

    /// A process being started refers to every open file of this one until it runs its
    /// program, the folder's included; the folder is free as soon as it is released all the same.
    @Test(.timeLimit(.minutes(1))) func aReleasedFolderIsFreeWhileProcessesStart() async throws {
        let directory = TemporaryFolder.current.appending(path: "LibraryLockTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let starting = Task.detached {
            while !Task.isCancelled {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
                try process.run()
                process.waitUntilExit()
            }
        }
        defer { starting.cancel() }
        var refused = 0
        for _ in 0..<20_000 {
            do {
                try LibraryLock(directory: directory).release()
            } catch LibraryLock.Failure.held {
                refused += 1
            }
        }
        #expect(refused == 0)
        starting.cancel()
        try await starting.value
    }
}
