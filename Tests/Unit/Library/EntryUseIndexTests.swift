import Foundation
import Testing
@testable import App

/// The uses of passages by entry: the newest in memory, the others in a table, each use in
/// exactly one part through commits, launches, deletions and changes that were undone.
@Suite(.temporaryFolder)
struct EntryUseIndexTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLocation() -> LibraryLocation {
        LibraryLocation(directory: TemporaryFolder.current.appending(path: "EntryUseIndexTests-\(UUID().uuidString)"))
    }

    private func reading(_ screen: Int) -> TextReading {
        TextReading(source: .recognition, passages: [
            .init(part: .frontWindow, text: "the text of screen \(screen)"), .init(part: .elsewhere, text: "a menu bar that every screen shows"),
        ])
    }

    private func record(_ screen: Int, asFrame frame: Int64, chunk: Int64 = 1, in library: Library) async throws {
        try await library.insert(FrameRecord(id: frame, date: start.addingTimeInterval(Double(frame)), chunkID: chunk, chunkIndex: Int(frame), windowSpanID: nil))
        try await library.setReading(reading(screen), forFrame: frame)
        try await library.commit()
    }

    /// What another connection can see: the table holds every use of the readings up to the
    /// last one moved and none after it, and nothing that is not a use.
    private func expectMoved(in database: SQLiteDatabase, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let moved = "(SELECT CAST(value AS INTEGER) FROM property WHERE name = 'entryUseReading')"
        let uses = "SELECT entryID, part = 2, readingID, position FROM readingPassage WHERE entryID IS NOT NULL"
        let faults = try database.query(
            """
            SELECT (SELECT COUNT(*) FROM (\(uses) AND readingID <= \(moved) EXCEPT SELECT * FROM entryUse)),
                (SELECT COUNT(*) FROM (SELECT * FROM entryUse EXCEPT \(uses) AND readingID <= \(moved)))
            """
        ) { [$0.integer(0), $0.integer(1)] }
        #expect(faults == [[0, 0]], sourceLocation: sourceLocation)
    }

    /// The first moment of a screen's own passage, found through its entries.
    private func firstFrame(ofScreen screen: Int, in library: Library) async throws -> Date? {
        try await library.passage(hash: reading(screen).passages[0].hash)?.firstDate
    }

    @Test(.timeLimit(.minutes(1))) func usesAreFoundThroughCommitsAndLaunches() async throws {
        let location = makeLocation()
        var library: Library! = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 1)
        for screen in 1...40 { try await record(screen, asFrame: Int64(screen), in: library) }
        // The uses are moved into the table as they grow, not one commit at a time.
        let moved = try database.query("SELECT COUNT(*) FROM entryUse") { $0.integer(0) }.first ?? 0
        #expect(moved > 40 && moved < 80)
        try expectMoved(in: database)
        // A screen whose uses are in the table, and the newest, whose uses are in memory.
        #expect(try await firstFrame(ofScreen: 1, in: library) == start.addingTimeInterval(1))
        #expect(try await firstFrame(ofScreen: 40, in: library) == start.addingTimeInterval(40))

        // The same screens again, and after a launch, when the newest are read again from their rows.
        for screen in 1...40 { try await record(screen, asFrame: Int64(100 + screen), in: library) }
        try await library.close()
        library = nil
        library = try Library(location: location, commitInterval: nil)
        #expect(try await firstFrame(ofScreen: 40, in: library) == start.addingTimeInterval(40))
        for screen in 41...60 { try await record(screen, asFrame: Int64(200 + screen), in: library) }
        #expect(try await firstFrame(ofScreen: 60, in: library) == start.addingTimeInterval(260))
        try expectMoved(in: database)
    }

    @Test(.timeLimit(.minutes(1))) func deletedUsesAreGoneAndNewReadingsAreFound() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for screen in 1...30 { try await record(screen, asFrame: Int64(screen), in: library) }
        try await library.sealChunk(id: 1, frameCount: 30, byteCount: 1)
        try await library.purge(before: start.addingTimeInterval(1000)).requireComplete()
        for table in ["readingPassage", "entryUse", "entry"] {
            #expect(try database.query("SELECT COUNT(*) FROM \(table)") { $0.integer(0) } == [0])
        }

        // A reading may take the identifier of a deleted one, and its uses are found all the same.
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(2000)))
        try await library.sealChunk(id: 2, frameCount: 30, byteCount: 1)
        for screen in 1...30 { try await record(screen, asFrame: Int64(2000 + screen), chunk: 2, in: library) }
        try expectMoved(in: database)
        for screen in [1, 30] {
            #expect(try await firstFrame(ofScreen: screen, in: library) == start.addingTimeInterval(Double(2000 + screen)))
        }
    }

    /// A use stored by a change that was undone is in neither part.
    @Test(.timeLimit(.minutes(1))) func aUseOfAnUndoneChangeIsNotFound() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for screen in 1...20 { try await record(screen, asFrame: Int64(screen), in: library) }
        // Frame 99 refuses its text: the reading and its uses are stored, then undone with the change.
        try await library.insert(FrameRecord(id: 99, date: start.addingTimeInterval(99), chunkID: 1, chunkIndex: 99, windowSpanID: nil))
        try await library.commit()
        try database.execute("CREATE TRIGGER refuse BEFORE UPDATE OF readingID ON frame WHEN NEW.id = 99 BEGIN SELECT RAISE(ABORT, 'refused'); END")
        await #expect(throws: (any Error).self) { try await library.setReading(reading(21), forFrame: 99) }
        try await library.commit()
        #expect(try await firstFrame(ofScreen: 21, in: library) == nil)
        for screen in 22...60 { try await record(screen, asFrame: Int64(screen), in: library) }
        try expectMoved(in: database)
        #expect(try database.query("SELECT COUNT(*) FROM entryUse WHERE readingID NOT IN (SELECT id FROM reading)") { $0.integer(0) } == [0])
    }
    /// The entries of a scope are those its readings show, whether they are worked out from
    /// the readings inside or from the others.
    @Test(.timeLimit(.minutes(1))) func aScopesEntriesAreTheSameFromEitherSide() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for screen in 1...30 { try await record(screen, asFrame: Int64(screen), in: library) }
        // A screen seen again at the end, so that its passage is inside a period that its first reading is not.
        try await record(1, asFrame: 31, in: library)
        for (first, last) in [(1.0, 29.0), (2.0, 31.0), (3.0, 4.0), (31.0, 31.0)] {
            let period = DateInterval(start: start.addingTimeInterval(first), end: start.addingTimeInterval(last))
            let scope = try #require(try await library.scope(of: SearchQuery(text: "x"), periods: [period], withPictures: false))
            let expected = try database.query(
                """
                SELECT DISTINCT use.entryID FROM frame JOIN readingPassage AS use ON use.readingID = frame.readingID
                WHERE frame.date BETWEEN ? AND ? AND use.entryID IS NOT NULL ORDER BY 1
                """,
                [period.start, period.end]
            ) { $0.integer(0) }
            let stored = try database.query("SELECT id FROM entry ORDER BY id") { $0.integer(0) }
            #expect(stored.filter(scope.entries.contains) == expected, "\(first) to \(last)")
        }
    }
}
