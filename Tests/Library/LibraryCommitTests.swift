import Foundation
import Testing
@testable import App

/// When the library's changes reach its file: gathered and committed together, and at once
/// where something outside the database depends on them.
@Suite(.temporaryFolder)
struct LibraryCommitTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLocation() -> LibraryLocation {
        LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibraryCommitTests-\(UUID().uuidString)"))
    }

    /// How many frames another connection finds in the file: the committed ones.
    private func committedFrameCount(at location: LibraryLocation) throws -> Int {
        let database = try SQLiteDatabase(url: location.databaseURL)
        return try database.query("SELECT COUNT(*) FROM frame") { Int($0.integer(0)) }.first ?? 0
    }

    private func insertFrames(_ identifiers: ClosedRange<Int64>, in library: Library) async throws {
        for id in identifiers {
            try await library.insert(
                FrameRecord(id: id, date: start.addingTimeInterval(Double(id)), chunkID: 1, chunkIndex: Int(id), windowSpanID: nil)
            )
        }
    }

    private func insertChunk(in library: Library) async throws {
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
    }

    @Test(.timeLimit(.minutes(1))) func changesAreGatheredAndCommittedTogether() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        // A chunk's row is committed at once: its file is made next.
        try await insertChunk(in: library)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT COUNT(*) FROM chunk") { $0.integer(0) } == [1])

        let before = await library.writtenPageCount()
        try await insertFrames(1...50, in: library)
        // The library reads its own changes before they are committed; the file has none yet.
        #expect(try await library.pictureProgress().total == 50)
        #expect(try committedFrameCount(at: location) == 0)
        #expect(await library.writtenPageCount() == before)
        try await library.commit()
        #expect(try committedFrameCount(at: location) == 50)
        // One commit writes each page once: far fewer pages than a commit for each frame would.
        #expect(await library.writtenPageCount() - before < 50)
        // With nothing gathered there is nothing to commit.
        try await library.commit()
    }

    @Test(.timeLimit(.minutes(1))) func gatheredChangesAreCommittedAfterTheInterval() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: .milliseconds(200))
        try await insertChunk(in: library)
        try await insertFrames(1...3, in: library)
        // The commit comes when the library's timer fires; the test's time limit ends a wait
        // for one that never does.
        while try committedFrameCount(at: location) < 3 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try committedFrameCount(at: location) == 3)
        // The next change begins the next gathering.
        try await insertFrames(4...4, in: library)
        while try committedFrameCount(at: location) < 4 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try committedFrameCount(at: location) == 4)
    }

    @Test(.timeLimit(.minutes(1))) func aChangeThatFailsIsUndoneAloneAndTheOthersStay() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        try await insertChunk(in: library)
        try await insertFrames(1...2, in: library)
        // The same identifier again, and a frame of a chunk that is not there.
        await #expect(throws: (any Error).self) { try await insertFrames(2...2, in: library) }
        await #expect(throws: (any Error).self) {
            try await library.insert(FrameRecord(id: 9, date: start, chunkID: 7, chunkIndex: 0, windowSpanID: nil))
        }
        try await insertFrames(3...3, in: library)
        try await library.commit()
        #expect(try committedFrameCount(at: location) == 3)
    }

    @Test(.timeLimit(.minutes(1))) func changesGatheredAreCommittedWhenTheLibraryIsClosed() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        try await insertChunk(in: library)
        try await insertFrames(1...5, in: library)
        #expect(try committedFrameCount(at: location) == 0)
        try await library.close()
        #expect(try committedFrameCount(at: location) == 5)
    }

    /// A store made from the entries is given only entries that are committed.
    @Test(.timeLimit(.minutes(1))) func theEntryMarksCommit() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        try await insertChunk(in: library)
        try await insertFrames(1...1, in: library)
        try await library.setReading(TextReading(windowLines: ["harbor"]), forFrame: 1)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT COUNT(*) FROM entry") { $0.integer(0) } == [0])
        let marks = try await library.entryMarks()
        #expect(try database.query("SELECT COUNT(*) FROM entry") { $0.integer(0) } == [marks.lastIdentifier])
        // An entry that came after the marks is not among those given up to them.
        try await insertFrames(2...2, in: library)
        try await library.setReading(TextReading(windowLines: ["lighthouse"]), forFrame: 2)
        #expect(try await library.entryIdentifiers(after: 0, upTo: marks.lastIdentifier, limit: 100).count == Int(marks.lastIdentifier))
        #expect(try await library.entryTexts(after: 0, upTo: marks.lastIdentifier, limit: 100).map(\.words).contains("lighthouse") == false)
    }

    /// The log of writes goes into the database file once it holds the pages of a checkpoint.
    @Test(.timeLimit(.minutes(1))) func theLogOfWritesIsMovedIntoTheFile() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        try await insertChunk(in: library)
        let log = URL(fileURLWithPath: location.databaseURL.path + "-wal")
        func logSize() throws -> Int { try log.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        var sizes: [Int] = []
        for round in 0..<40 {
            try await insertFrames(Int64(round * 2_000 + 1)...Int64(round * 2_000 + 2_000), in: library)
            try await library.commit()
            sizes.append(try logSize())
        }
        // The log is used again from its start after each checkpoint: it does not grow with the writes.
        let written = await library.writtenPageCount()
        #expect(written > 3_000)
        #expect(sizes.max() ?? 0 < 3_000 * 4_120)
    }
}
