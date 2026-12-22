import Foundation
import Testing
@testable import App

/// Which stored movie to read after a reader change, a failure or an interruption.
@Suite(.temporaryFolder)
struct FramesAwaitingTextTests {
    private let device = DeviceIdentity(identifier: "TEST", model: "Test1,1")

    private func date(_ id: Int64) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(id))
    }

    /// The first frame's ID also identifies its file.
    private func library(chunks: [[Int64]], withText: [Int64]) async throws -> Library {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, device: device)
        for frames in chunks {
            let chunk = try #require(frames.first)
            try await library.insert(ChunkRecord(
                id: chunk, relativePath: "\(chunk).mov", displayID: 1, width: 10, height: 10, startDate: date(chunk)
            ))
            for (index, id) in frames.enumerated() {
                try await library.insert(FrameRecord(id: id, date: date(id), chunkID: chunk, chunkIndex: index, windowSpanID: nil))
            }
            try await library.sealChunk(id: chunk, frameCount: frames.count, byteCount: 1)
        }
        let reading = TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Existing text")])
        for id in withText { try await library.setReading(reading, forFrame: id) }
        try await library.prepareText(for: "new-reader")
        return library
    }

    @Test func rebuildingTheIndexKeepsPendingAttempts() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try Library.migrate(database, at: location, through: "soundTracks", device: device)
        try database.execute("""
            INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, frameCount, isSealed)
                VALUES (1, '1.mov', 1, 10, 10, 0, 4, 1);
            INSERT INTO frame (id, date, chunkID, chunkIndex, textState, textTries)
                VALUES (1, 1, 1, 0, 3, 0), (2, 2, 1, 1, 3, 2), (3, 3, 1, 2, 1, 0), (4, 4, 1, 3, 0, 0);
            """)
        try Library.migrate(database, at: location, through: "missingReadingsFirst", device: device)
        let pending = try database.query("""
            SELECT id, textState, textTries FROM frame INDEXED BY frame_awaitingText
            WHERE textState IN (0, 3) ORDER BY id
            """) { [$0.integer(0), $0.integer(1), $0.integer(2)] }
        #expect(pending == [[1, 3, 0], [2, 3, 2], [4, 0, 0]])
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
    }

    @Test func theDateIndexGainsEachFramesNumberAndWindow() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try Library.migrate(database, at: location, through: "missingReadingsFirst", device: device)
        try database.execute("""
            INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, frameCount, isSealed)
                VALUES (1, '1.mov', 1, 10, 10, 0, 3, 1);
            INSERT INTO frame (id, date, chunkID, chunkIndex) VALUES (1, 2, 1, 0), (2, 1, 1, 1), (3, 2, 1, 2);
            """)
        try Library.migrate(database, at: location, through: "windowsInTheDateIndex", device: device)
        #expect(try database.query("PRAGMA index_info(frame_date)") { $0.text(2) } == ["date", "id", "windowSpanID"])
        let newestFirst = "SELECT id, windowSpanID FROM frame INDEXED BY frame_date WHERE date <= 2 ORDER BY date DESC, id DESC"
        #expect(try database.query(newestFirst) { $0.integer(0) } == [3, 1, 2])
        let plan = try database.query("EXPLAIN QUERY PLAN " + newestFirst) { $0.text(3) }
        #expect(plan.contains { $0.contains("COVERING INDEX frame_date") })
        #expect(!plan.contains { $0.contains("TEMP B-TREE") })
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
    }

    /// The reader each frame names: `nil` for a frame never read or read before readers were kept.
    private func readers(of library: Library) async throws -> [Int64: String?] {
        try await library.commit()
        let rows = try SQLiteDatabase.beside(library).query(
            "SELECT frame.id, textReader.provenance FROM frame LEFT JOIN textReader ON textReader.id = frame.textReaderID"
        ) { ($0.integer(0), $0.isNull(1) ? nil : $0.text(1)) }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    @Test func framesReadBeforeReadersWereKeptNameTheReaderTheLibraryWasPreparedFor() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try Library.migrate(database, at: location, through: "deletedStretches", device: device)
        // Read, waiting to be read again, cannot be read, did not finish.
        try database.execute("""
            INSERT INTO property (name, value) VALUES ('textProvenance', 'old-reader');
            INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, frameCount, isSealed)
                VALUES (1, '1.mov', 1, 10, 10, 0, 4, 1);
            INSERT INTO frame (id, date, chunkID, chunkIndex, textState) VALUES (1, 1, 1, 0, 1), (2, 2, 1, 1, 0), (3, 3, 1, 2, 2), (4, 4, 1, 3, 3);
            """)
        try Library.migrate(database, at: location, through: "frameTextReaders", device: device)
        let readers = try database.query(
            "SELECT frame.id, textReader.provenance FROM frame LEFT JOIN textReader ON textReader.id = frame.textReaderID ORDER BY frame.id"
        ) { $0.isNull(1) ? nil : $0.text(1) }
        #expect(readers == ["old-reader", nil, nil, nil])
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
    }

    @Test func aFrameKeepsItsReaderUntilANewReaderReadsIt() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, device: device)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(1)))
        for id: Int64 in 1...3 {
            try await library.insert(FrameRecord(id: id, date: date(id), chunkID: 1, chunkIndex: Int(id) - 1, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: 1)
        try await library.prepareText(for: "old-reader")
        let reading = TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Existing text")])
        try await library.setReading(reading, forFrame: 1)
        try await library.setNoText(forFrame: 2)
        #expect(try await readers(of: library) == [1: "old-reader", 2: "old-reader", 3: nil])
        try await library.prepareText(for: "new-reader")
        // Both wait to be read again, with the text, or none, that the old reader found.
        #expect(Set(try await library.framesAwaitingText(limit: 10).map(\.frame.id)) == [1, 2, 3])
        #expect(try await readers(of: library) == [1: "old-reader", 2: "old-reader", 3: nil])
        try await library.setReading(reading, forFrame: 1)
        #expect(try await readers(of: library) == [1: "new-reader", 2: "old-reader", 3: nil])
        try await library.close()
    }

    @Test func backgroundWorkUsesIndexOrderAndSearchOnlyExaminesRecentFrames() async throws {
        let library = try await library(chunks: [[1], [2], [3]], withText: [3])
        let database = try SQLiteDatabase.beside(library)
        let background = Library.nextTextChunk(since: nil, skipping: [])
        let ordered = try database.query("EXPLAIN QUERY PLAN " + background.query, background.values) { $0.text(3) }
        #expect(ordered.contains { $0.contains("frame_awaitingText") })
        #expect(!ordered.contains { $0.contains("TEMP B-TREE") })
        let search = Library.nextTextChunk(since: date(2), skipping: [3])
        let recent = try database.query("EXPLAIN QUERY PLAN " + search.query, search.values) { $0.text(3) }
        #expect(recent.contains { $0.contains("SEARCH frame USING INDEX frame_date (date>?)") })
        try await library.close()
    }

    @Test func aMissingReadingGetsOneRetryBeforeRereads() async throws {
        let library = try await library(chunks: [[1], [2], [3], [4]], withText: [3, 4])
        try await library.setTextState(.unfinished, forFrame: 2)
        try await library.setTextState(.unfinished, forFrame: 4)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1])
        try await library.setTextState(.unfinished, forFrame: 1)
        // The newer retry with text can wait. Both missing readings have failed once.
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [2])
        #expect(try await library.framesAwaitingText(limit: 10, skipping: [2]).map(\.frame.id) == [1])
        #expect(try await library.framesAwaitingText(limit: 10, skipping: [1, 2]).map(\.frame.id) == [3])
        try await library.setTextState(.unfinished, forFrame: 2)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1])
        try await library.setTextState(.unfinished, forFrame: 1)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [3])
        try await library.setTextState(.read, forFrame: 3)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [4])
        try await library.setTextState(.read, forFrame: 4)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [2])
        try await library.close()
    }

    @Test func unfinishedFramesFromBeforeTriesWereCountedAlsoGetPriority() async throws {
        let library = try await library(chunks: [[1], [2], [3]], withText: [3])
        // The file-scoped update leaves the attempt count at zero.
        try await library.setTextState(.unfinished, forFrames: [1], readFrom: "1.mov")
        try await library.setTextState(.unfinished, forFrame: 2)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1])
        #expect(try await library.framesAwaitingText(limit: 10, since: date(1)).map(\.frame.id) == [3])
        #expect(try await library.framesAwaitingText(limit: 10, since: date(2), skipping: [3]).map(\.frame.id) == [2])
        #expect(try await library.framesAwaitingText(limit: 10, since: date(3), skipping: [3]).isEmpty)
        try await library.close()
    }

    @Test func aPreviouslyBlankFrameCanGainSearchableText() async throws {
        let library = try await library(chunks: [[1], [2], [3]], withText: [3])
        try await library.setNoText(forFrame: 1)
        try await library.setTextState(.unfinished, forFrame: 2)
        try await library.prepareText(for: "different-reader")
        // First, the old blank can get text. Skipping it leaves the retry ahead of the reread.
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1])
        #expect(try await library.framesAwaitingText(limit: 10, skipping: [1]).map(\.frame.id) == [2])
        #expect(try await library.framesAwaitingText(limit: 10, skipping: [1, 2]).map(\.frame.id) == [3])
        try await library.setNoText(forFrame: 1)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [2])
        try await library.close()
    }

    @Test func anInterruptionResumesInFileOrder() async throws {
        let library = try await library(chunks: [[1, 2, 3], [4]], withText: [1, 4])
        try await library.insert(ChunkRecord(id: 5, relativePath: "5.mov", displayID: 1, width: 10, height: 10, startDate: date(5)))
        try await library.insert(FrameRecord(id: 5, date: date(5), chunkID: 5, chunkIndex: 0, windowSpanID: nil))
        // The frame with text shares a file and attempt count with two missing readings.
        #expect(try await library.framesAwaitingText(limit: 2).map(\.frame.id) == [1, 2])
        try await library.setTextState(.read, forFrame: 1)
        #expect(try await library.framesAwaitingText(limit: 2).map(\.frame.id) == [2, 3])
        #expect(try await library.framesAwaitingText(limit: 2, skipping: [2]).map(\.frame.id) == [3])
        #expect(try await library.framesAwaitingText(limit: 2, skipping: [2, 3]).map(\.frame.id) == [4])
        #expect(try await library.framesAwaitingText(limit: 2, skipping: [2, 3, 4]).isEmpty)
        try await library.close()
    }
}
