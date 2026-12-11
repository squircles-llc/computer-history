import Foundation
import Testing
@testable import App

/// The stored text through long runs of steps drawn at random from a seed: frames stored,
/// commits, changes that fail and are undone, commits that fail, upkeep that fails, old
/// recordings deleted, everything deleted, and the library opened again. After each
/// run of steps every frame left reads what was stored for it, the rows by hash are
/// whole, and every value is where its row says.
@Suite(.temporaryFolder)
struct StoredRowsRandomizedTests {
    /// SplitMix64 (Steele, Lea and Flood, 2014): the same steps for the same seed.
    private struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    private static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    /// The place in a chunk of a frame whose reading is refused, and of one whose
    /// transaction cannot be committed (the triggers of `run`).
    private static let refusedIndex = 1_000_001
    private static let poisonedIndex = 1_000_002

    /// A screen's text. Screens share lines with their neighbours and differ in length,
    /// so that passages are stored once for several readings and blocks fill unevenly.
    private static func content(_ screen: Int) -> FrameContent {
        FrameContent(lines: (0..<(20 + screen * 37 % 180)).map { line in
            let owner = line.isMultiple(of: 3) ? screen / 4 : screen
            return FrameContent.Line(
                text: "screen \(owner) line \(line) " + String(repeating: "word\(owner)x\(line) ", count: 4),
                box: CGRect(x: 0.1, y: Double(line) / 250, width: 0.5 + Double(screen % 7) / 100, height: 0.003), isInFrontWindow: line < 100
            )
        })
    }

    /// What the test knows of the library it drives.
    private struct Model {
        /// The screen each frame shows, of the frames committed; `nil` for a frame without a reading.
        var committed: [Int64: Int?] = [:]
        /// The same of the frames stored since the last commit.
        var pending: [Int64: Int?] = [:]
        /// Whether the changes since the last commit cannot be committed.
        var isPoisoned = false
        var chunk: Int64 = 0
        /// The first frame of each chunk that was sealed, by chunk.
        var sealed: [(chunk: Int64, firstFrame: Int64)] = []
        var chunkFirstFrame: Int64 = 1
        var nextFrame: Int64 = 1
        var isPackingStopped = false
    }

    @Test(.timeLimit(.minutes(10)), arguments: [1, 2, 3, 5, 8, 13, 21, 34] as [UInt64])
    func theStoredTextStaysWhole(seed: UInt64) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "StoredRowsRandomizedTests-\(seed)-\(UUID().uuidString)"))
        var generator = Generator(state: seed)
        var library: Library! = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        // What makes a change fail after it stored its rows, and a commit fail: a frame
        // marked by its place in its chunk is refused its reading, or leaves a row that
        // refers to nothing, which the commit finds.
        try database.execute(
            """
            CREATE TABLE trap (chunkID INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER refuse BEFORE UPDATE OF readingID ON frame WHEN new.chunkIndex = \(Self.refusedIndex) BEGIN
                SELECT RAISE(ABORT, 'refused');
            END;
            CREATE TRIGGER poison AFTER INSERT ON frame WHEN new.chunkIndex = \(Self.poisonedIndex) BEGIN
                INSERT INTO trap (chunkID) VALUES (-1);
            END;
            """
        )
        var model = Model()

        /// Commits, or finds that the changes cannot be committed and are gone.
        func commit() async throws {
            if model.isPoisoned {
                await #expect(throws: (any Error).self) { try await library.commit() }
            } else {
                try await library.commit()
                model.committed.merge(model.pending) { $1 }
            }
            model.pending = [:]
            model.isPoisoned = false
        }
        func beginChunk() async throws {
            model.chunk += 1
            model.chunkFirstFrame = model.nextFrame
            let date = Self.start.addingTimeInterval(Double(model.nextFrame))
            try await library.insert(ChunkRecord(id: model.chunk, relativePath: "\(model.chunk).mov", displayID: 1, width: 10, height: 10, startDate: date))
        }
        func sealChunk() async throws {
            try await library.sealChunk(id: model.chunk, frameCount: .max, byteCount: 1)
            model.sealed.append((model.chunk, model.chunkFirstFrame))
        }
        /// The text of every entry read at once is the text its passage gives when read alone.
        func expectEntriesRead() async throws {
            let entries = try await library.entryTexts(after: 0, upTo: .max, limit: .max)
            let passages = try database.query("SELECT id, passageID FROM entry ORDER BY id") { ($0.integer(0), $0.optionalInteger(1)) }
            #expect(entries.map(\.id) == passages.map(\.0), "seed \(seed)")
            let alone = Dictionary(uniqueKeysWithValues: try await library.passages(identifiers: passages.compactMap(\.1)).map { ($0.id, $0.text) })
            for (entry, (_, passage)) in zip(entries, passages) {
                #expect(entry.passage == passage.flatMap { alone[$0] }, "seed \(seed), entry \(entry.id)")
            }
        }
        func expectFramesRead(_ frames: [Int64]) async throws {
            for frame in frames {
                let screen = (model.pending[frame] ?? model.committed[frame]) ?? nil
                #expect(try await library.content(forFrame: frame)?.reading == screen.map { Self.content($0).reading }, "seed \(seed), frame \(frame)")
            }
        }
        /// What must hold of the committed rows, read apart from the library.
        func expectWhole() throws {
            #expect(try database.query("SELECT COUNT(*) FROM frame") { Int($0.integer(0)) } == [model.committed.count], "seed \(seed)")
            for table in ["passage", "reading"] {
                let moved = "(SELECT CAST(value AS INTEGER) FROM property WHERE name = '\(table)HashRow')"
                let faults = try database.query(
                    """
                    SELECT (SELECT COUNT(*) - COUNT(DISTINCT hash) FROM \(table)),
                        (SELECT COUNT(*) FROM \(table) WHERE id <= \(moved) AND NOT EXISTS (SELECT 1 FROM \(table)Hash AS h WHERE h.hash = \(table).hash AND h.id = \(table).id)),
                        (SELECT COUNT(*) FROM \(table)Hash AS h WHERE h.id > \(moved) OR NOT EXISTS (SELECT 1 FROM \(table) WHERE id = h.id AND hash = h.hash))
                    """
                ) { [$0.integer(0), $0.integer(1), $0.integer(2)] }
                #expect(faults == [[0, 0, 0]], "seed \(seed), \(table)")
            }
            for (owner, column, every) in [("passage", BlockedColumn.passageText, true), ("reading", .readingLayout, false)] {
                var places: [Int64: Int] = [:]
                var firsts: [Int64] = []
                var last: Int64 = .min
                for (first, data) in try database.query("SELECT firstID, data FROM \(column.blocks) ORDER BY firstID", map: { ($0.integer(0), $0.data(1)) }) {
                    let rows = try ValueBlock(data: data).rows.sorted()
                    // Each block holds rows after those of the block before, from its first row on.
                    #expect(rows.first ?? .min >= first && first > last, "seed \(seed), \(column.blocks) \(first)")
                    last = rows.last ?? last
                    firsts.append(first)
                    for row in rows { places[row, default: 0] += 1 }
                }
                for row in try database.query("SELECT id FROM \(column.recent)", map: { $0.integer(0) }) {
                    #expect(row > last, "seed \(seed), \(column.recent) \(row)")
                    places[row, default: 0] += 1
                }
                let owners = Set(try database.query(
                    "SELECT id FROM \(owner)\(every ? "" : " WHERE source = '\(TextReading.Source.recognition.rawValue)'")", map: { $0.integer(0) }
                ))
                // Every row has its value in one place, and no value is of a row that is gone.
                #expect(Set(places.keys) == owners, "seed \(seed), \(column.value)")
                #expect(places.values.allSatisfy { $0 == 1 }, "seed \(seed), \(column.value)")
            }
        }

        try await beginChunk()
        for step in 0..<400 {
            switch Int.random(in: 0..<100, using: &generator) {
            case 0..<62:
                // A frame and its text: mostly as it should go, sometimes refused, sometimes poisoned.
                let frame = model.nextFrame
                model.nextFrame += 1
                let screen = Int.random(in: 1...60, using: &generator)
                let kind = Int.random(in: 0..<24, using: &generator)
                let index = kind == 0 ? Self.refusedIndex : kind == 1 ? Self.poisonedIndex : Int(frame - model.chunkFirstFrame)
                try await library.insert(FrameRecord(id: frame, date: Self.start.addingTimeInterval(Double(frame)), chunkID: model.chunk, chunkIndex: index, windowSpanID: nil))
                if kind == 0 {
                    await #expect(throws: (any Error).self) { try await library.setReading(Self.content(screen).reading, forFrame: frame) }
                    model.pending[frame] = .some(nil)
                } else {
                    try await library.setReading(Self.content(screen).reading, forFrame: frame)
                    model.pending[frame] = screen
                    if kind == 1 { model.isPoisoned = true }
                }
            case 62..<80:
                try await commit()
                try await expectFramesRead((0..<8).compactMap { _ in model.committed.keys.randomElement(using: &generator) })
            case 80..<85:
                try await commit()
                try await sealChunk()
                try await beginChunk()
            case 85..<91:
                // The recordings before a chunk go, or all of them.
                try await commit()
                try await sealChunk()
                try await beginChunk()
                let everything = Int.random(in: 0..<5, using: &generator) == 0
                let firstKept = everything ? model.nextFrame : model.sealed.randomElement(using: &generator)?.firstFrame ?? model.nextFrame
                try await library.purge(before: Self.start.addingTimeInterval(Double(firstKept)))
                model.committed = model.committed.filter { $0.key >= firstKept }
                model.sealed.removeAll { $0.firstFrame < firstKept }
                try expectWhole()
                try await expectFramesRead(Array(model.committed.keys))
            case 91..<96:
                // The app is gone and opened again. A library that is closed commits what it can.
                if model.isPoisoned {
                    await #expect(throws: (any Error).self) { try await library.close() }
                } else {
                    try await library.close()
                    model.committed.merge(model.pending) { $1 }
                }
                library = nil
                model.pending = [:]
                model.isPoisoned = false
                library = try Library(location: location, commitInterval: nil)
                try expectWhole()
                try await expectFramesRead(Array(model.committed.keys))
                try await expectEntriesRead()
            case 96..<99:
                // Packing is stopped, or allowed again: the upkeep fails and the commits go on.
                try await commit()
                try database.execute(
                    model.isPackingStopped
                        ? "DROP TRIGGER noBlock"
                        : "CREATE TRIGGER noBlock BEFORE INSERT ON readingLayoutBlock BEGIN SELECT RAISE(ABORT, 'no block'); END"
                )
                model.isPackingStopped.toggle()
            default:
                try await commit()
                try await library.deleteAll()
                model.committed = [:]
                model.sealed = []
                try await beginChunk()
                try expectWhole()
            }
            if step.isMultiple(of: 50) { try await expectFramesRead(Array(model.pending.keys)) }
        }
        try await commit()
        try expectWhole()
        try await expectFramesRead(Array(model.committed.keys))
        try await expectEntriesRead()
    }
}
