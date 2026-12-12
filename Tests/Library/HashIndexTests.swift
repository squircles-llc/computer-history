import Foundation
import Testing
@testable import App

/// Rows found by their hashes: the newest in memory, the others in a table, and each
/// passage, reading and picture kept once through commits, launches, deletions and
/// changes that were undone.
@Suite(.temporaryFolder)
struct HashIndexTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLocation() -> LibraryLocation {
        LibraryLocation(directory: TemporaryFolder.current.appending(path: "HashIndexTests-\(UUID().uuidString)"))
    }

    private func reading(_ screen: Int) -> TextReading {
        TextReading(source: .recognition, passages: [
            .init(part: .frontWindow, text: "the text of screen \(screen)"), .init(part: .elsewhere, text: "a menu bar that every screen shows"),
        ])
    }

    private func record(_ screen: Int, asFrame frame: Int64, in library: Library) async throws {
        try await library.insert(FrameRecord(id: frame, date: start.addingTimeInterval(Double(frame)), chunkID: 1, chunkIndex: Int(frame), windowSpanID: nil))
        try await library.setReading(reading(screen), forFrame: frame)
        try await library.commit()
    }

    /// What must hold of a table and its rows by hash, whatever was stored and deleted.
    private func expectWhole(_ table: String, in database: SQLiteDatabase, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let moved = "(SELECT CAST(value AS INTEGER) FROM property WHERE name = '\(table)HashRow')"
        let faults = try database.query(
            """
            SELECT (SELECT COUNT(*) - COUNT(DISTINCT hash) FROM \(table)),
                (SELECT COUNT(*) FROM \(table) WHERE id <= \(moved) AND NOT EXISTS (SELECT 1 FROM \(table)Hash AS h WHERE h.hash = \(table).hash AND h.id = \(table).id)),
                (SELECT COUNT(*) FROM \(table)Hash AS h WHERE h.id > \(moved) OR NOT EXISTS (SELECT 1 FROM \(table) WHERE id = h.id AND hash = h.hash))
            """
        ) { [$0.integer(0), $0.integer(1), $0.integer(2)] }
        #expect(faults == [[0, 0, 0]], "\(table)", sourceLocation: sourceLocation)
    }

    @Test(.timeLimit(.minutes(1))) func rowsAreKeptOnceThroughCommitsAndLaunches() async throws {
        let location = makeLocation()
        var library: Library! = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for screen in 1...40 { try await record(screen, asFrame: Int64(screen), in: library) }
        // Each screen's own passage and the one they share; each reading once.
        #expect(try database.query("SELECT COUNT(*) FROM passage") { $0.integer(0) } == [41])
        #expect(try database.query("SELECT COUNT(*) FROM reading") { $0.integer(0) } == [40])
        // The hashes are moved into the table as the rows grow, not one commit at a time.
        let moved = try database.query("SELECT COUNT(*) FROM passageHash") { $0.integer(0) }.first ?? 0
        #expect(moved > 20)
        for table in ["passage", "reading"] { try expectWhole(table, in: database) }

        // The same screens again: found in the table and in memory.
        for screen in 1...40 { try await record(screen, asFrame: Int64(100 + screen), in: library) }
        #expect(try database.query("SELECT COUNT(*) FROM passage") { $0.integer(0) } == [41])
        #expect(try database.query("SELECT COUNT(*) FROM reading") { $0.integer(0) } == [40])
        #expect(try await library.passage(hash: reading(40).passages[0].hash)?.text == "the text of screen 40")
        #expect(try await library.passage(hash: reading(1).passages[0].hash)?.text == "the text of screen 1")
        #expect(try await library.passage(hash: Data(repeating: 0, count: 16)) == nil)

        // And after a launch, when the newest are read again from their rows.
        try await record(41, asFrame: 200, in: library)
        try await library.close()
        library = nil
        library = try Library(location: location, commitInterval: nil)
        for screen in 1...41 { try await record(screen, asFrame: Int64(300 + screen), in: library) }
        #expect(try database.query("SELECT COUNT(*) FROM passage") { $0.integer(0) } == [42])
        #expect(try database.query("SELECT COUNT(*) FROM reading") { $0.integer(0) } == [41])
        for table in ["passage", "reading"] { try expectWhole(table, in: database) }
    }

    @Test(.timeLimit(.minutes(1))) func deletedRowsAreNotFoundAndTheirTextIsStoredAnew() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for screen in 1...30 { try await record(screen, asFrame: Int64(screen), in: library) }
        try await library.sealChunk(id: 1, frameCount: 30, byteCount: 1)
        try await library.purge(before: start.addingTimeInterval(1000)).requireComplete()
        for table in ["passage", "reading", "passageHash", "readingHash"] {
            #expect(try database.query("SELECT COUNT(*) FROM \(table)") { $0.integer(0) } == [0])
        }
        #expect(try await library.passage(hash: reading(1).passages[0].hash) == nil)

        // A reading's row may take the identifier of a deleted one; it is found all the same.
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(2000)))
        for round in 0..<2 {
            for screen in 1...30 {
                let frame = Int64(2000 + round * 100 + screen)
                try await library.insert(FrameRecord(id: frame, date: start.addingTimeInterval(Double(frame)), chunkID: 2, chunkIndex: Int(frame), windowSpanID: nil))
                try await library.setReading(reading(screen), forFrame: frame)
                try await library.commit()
            }
        }
        #expect(try database.query("SELECT COUNT(*) FROM passage") { $0.integer(0) } == [31])
        #expect(try database.query("SELECT COUNT(*) FROM reading") { $0.integer(0) } == [30])
        for table in ["passage", "reading"] { try expectWhole(table, in: database) }
        let stored = try #require(try database.query("SELECT readingID FROM frame WHERE id = 2101") { $0.integer(0) }.first)
        #expect(try await library.reading(id: stored) == reading(1))
    }

    /// A picture stored by a change that was undone is not found by the next one.
    @Test(.timeLimit(.minutes(1))) func aRowOfAnUndoneChangeIsNotFound() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: .exact(dimension: 2))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        let picture = FramePicture(hash: Data([7]), vector: VectorRanges.exact(dimension: 2).coded([1, 0]), box: CGRect(x: 0, y: 0, width: 1, height: 1))
        // The picture's row is stored, then undone with the change when its frame's row fails.
        try await library.commit()
        try database.execute("CREATE TRIGGER failing BEFORE INSERT ON framePicture BEGIN SELECT RAISE(ABORT, 'failing'); END")
        await #expect(throws: (any Error).self) { try await library.setPictures([picture], forFrame: 1) }
        try await library.commit()
        try database.execute("DROP TRIGGER failing")
        try await library.setPictures([picture], forFrame: 1)
        try await library.commit()
        #expect(try database.query("SELECT COUNT(*) FROM picture") { $0.integer(0) } == [1])
        #expect(try database.query("SELECT COUNT(*) FROM framePicture JOIN picture ON picture.id = framePicture.pictureID") { $0.integer(0) } == [1])
        #expect(try await library.knownPictures(amongHashes: [Data([7]), Data([8])]) == [Data([7])])
        try expectWhole("picture", in: database)
    }

    /// Nothing but the library keeps a hash to one row. A row that something else stored
    /// with the hash of another does not stop the commits, and the first row keeps the hash.
    @Test(.timeLimit(.minutes(1))) func aHashStoredTwiceDoesNotStopTheCommits() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for screen in 1...30 { try await record(screen, asFrame: Int64(screen), in: library) }
        // A second row for a hash that is in the table and one for a hash that is in memory
        // only, as a second writer would leave them.
        var screen = 30
        var newest: (id: Int64, hash: Data)?
        while newest == nil {
            screen += 1
            try await record(screen, asFrame: Int64(screen), in: library)
            newest = try database.query(
                "SELECT id, hash FROM passage WHERE id > (SELECT CAST(value AS INTEGER) FROM property WHERE name = 'passageHashRow') ORDER BY id DESC LIMIT 1"
            ) { ($0.integer(0), $0.data(1)) }.first
        }
        let inMemory = try #require(newest)
        let twice = [(hash: reading(1).passages[0].hash, text: "the text of screen 1"), (hash: inMemory.hash, text: "the text of screen \(screen)")]
        #expect(reading(screen).passages[0].hash == inMemory.hash)
        for (hash, text) in twice {
            try database.run("INSERT INTO passage (hash) VALUES (?)", hash)
            try database.run("INSERT INTO passageText (id, text) VALUES (?, ?)", database.lastInsertedRowID, text)
        }
        // Enough new rows for the hashes in memory to be moved, more than once.
        for later in (screen + 1)...120 { try await record(later, asFrame: Int64(later), in: library) }
        #expect(try database.query("SELECT COUNT(*) FROM frame WHERE readingID IS NOT NULL") { $0.integer(0) } == [120])
        // The rows stored twice were among those moved, and the move kept the first of each.
        #expect(try database.query("SELECT CAST(value AS INTEGER) FROM property WHERE name = 'passageHashRow'") { $0.integer(0) }.first ?? 0 > inMemory.id + 2)
        for (hash, text) in twice {
            #expect(try database.query("SELECT COUNT(*) FROM passage WHERE hash = ?", [hash]) { $0.integer(0) } == [2])
            let first = try database.query("SELECT MIN(id) FROM passage WHERE hash = ?", [hash]) { $0.integer(0) }
            #expect(try database.query("SELECT id FROM passageHash WHERE hash = ?", [hash]) { $0.integer(0) } == first)
            #expect(try await library.passage(hash: hash)?.text == text)
        }
        #expect(try await library.passage(hash: reading(120).passages[0].hash)?.text == "the text of screen 120")
        // Stored again, the text takes no third row.
        try await record(screen, asFrame: 200, in: library)
        try await record(1, asFrame: 201, in: library)
        #expect(try database.query("SELECT COUNT(*) FROM passage") { $0.integer(0) } == [123])
    }
}
