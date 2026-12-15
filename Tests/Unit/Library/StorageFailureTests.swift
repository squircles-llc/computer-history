import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import App

/// Why the library could not be opened or written, read from the errors' own codes.
@Suite(.temporaryFolder) struct StorageFailureTests {
    @Test func theCodesSayTheFailure() {
        #expect(StorageFailure(SQLiteError(code: 13, message: "")) == .diskFull)
        #expect(StorageFailure(SQLiteError(code: 11, message: "")) == .damaged)
        #expect(StorageFailure(SQLiteError(code: 26, message: "")) == .damaged)
        // An extended code is read by its primary one: SQLITE_CORRUPT_INDEX.
        #expect(StorageFailure(SQLiteError(code: 11 | (3 << 8), message: "")) == .damaged)
        #expect(StorageFailure(SQLiteError(code: 3, message: "")) == .notPermitted)
        #expect(StorageFailure(SQLiteError(code: 1, message: "")) == nil)
        #expect(StorageFailure(CocoaError(.fileWriteOutOfSpace)) == .diskFull)
        #expect(StorageFailure(CocoaError(.fileWriteNoPermission)) == .notPermitted)
        #expect(StorageFailure(POSIXError(.ENOSPC)) == .diskFull)
        #expect(StorageFailure(POSIXError(.EACCES)) == .notPermitted)
        #expect(StorageFailure(NSError(domain: AVFoundationErrorDomain, code: AVError.Code.diskFull.rawValue)) == .diskFull)
        // The error under another says it.
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError])
        #expect(StorageFailure(wrapped) == .diskFull)
        #expect(StorageFailure(CocoaError(.fileReadCorruptFile)) == nil)
        #expect(StorageFailure(Library.MigrationError.unknownMigrations(["later"])) == nil)
    }

    /// A library whose database file is not a database is damaged.
    @Test func aDatabaseThatIsNotOneIsDamaged() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Damaged-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 8192).write(to: location.databaseURL)
        #expect(throws: (any Error).self) { try Library(location: location) }
        do {
            _ = try Library(location: location)
        } catch {
            #expect(StorageFailure(error) == .damaged)
        }
    }

    /// A library in a folder the app may not write is not permitted.
    @Test func aFolderThatCannotBeWrittenIsNotPermitted() throws {
        let parent = TemporaryFolder.current.appending(path: "Locked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        do {
            _ = try Library(location: LibraryLocation(directory: parent.appending(path: "Library")))
            Issue.record("The library opened in a folder that cannot be written.")
        } catch {
            #expect(StorageFailure(error) == .notPermitted)
        }
    }

    /// Frames that cannot be stored are reported with why, and once they are stored again.
    @Test(.timeLimit(.minutes(1))) func thePipelineSaysWhyFramesAreNotStored() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Pipeline-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        let reported = Mutex<[CapturePipeline.Storage]>([])
        pipeline.observeStorage { [weak pipeline] in
            if let pipeline { reported.withLock { $0.append(pipeline.storage) } }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: location.chunksDirectory.path)
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["One"]), displayID: 1, date: Date()))
        await pipeline.seal()
        #expect(reported.withLock { $0 } == [.notStoring(.notPermitted)])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: location.chunksDirectory.path)
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Two"]), displayID: 1, date: Date().addingTimeInterval(2)))
        await pipeline.seal()
        #expect(reported.withLock { $0 } == [.notStoring(.notPermitted), .storing])
        try await library.close()
    }
}
