import Foundation
import Testing
@testable import App

/// Values kept in blocks: what a block gives back, when rows are packed, what a deletion
/// takes out, and a library stored before blocks.
@Suite(.temporaryFolder)
struct ValueBlockTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLocation() -> LibraryLocation {
        LibraryLocation(directory: TemporaryFolder.current.appending(path: "ValueBlockTests-\(UUID().uuidString)"))
    }

    /// A screen's text: lines that no other screen has, so that each screen has passages of its own.
    private func content(_ screen: Int) -> FrameContent {
        FrameContent(lines: (0..<220).map { line in
            FrameContent.Line(
                text: "screen \(screen) line \(line) " + String(repeating: "word\(screen)x\(line) ", count: 4),
                box: CGRect(x: 0.1, y: Double(line) / 250, width: 0.5 + Double(screen % 7) / 100, height: 0.003), isInFrontWindow: true
            )
        })
    }

    /// What the library holds of a frame's text, as a reading: boxes are stored less exactly than they are given.
    private func stored(_ frame: Int64, in library: Library) async throws -> TextReading? {
        try await library.content(forFrame: frame)?.reading
    }

    /// Stores a frame for each screen with its text, and commits.
    private func record(_ screens: ClosedRange<Int>, in library: Library) async throws {
        if screens.lowerBound == 1 {
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        }
        for screen in screens {
            let id = Int64(screen)
            try await library.insert(FrameRecord(id: id, date: start.addingTimeInterval(Double(screen)), chunkID: 1, chunkIndex: screen - 1, windowSpanID: nil))
            try await library.setReading(content(screen).reading, forFrame: id)
        }
        try await library.commit()
    }

    @Test func aBlockGivesBackItsValues() throws {
        let values: [Int64: Data] = [3: Data("three".utf8), 7: Data(), 9: Data(repeating: 7, count: 100_000), -1: Data([0, 255])]
        let block = try ValueBlock(data: try ValueBlock(values: values).data)
        #expect(block.values == values)
        #expect(try ValueBlock(data: try ValueBlock(values: [:]).data).values.isEmpty)
        // Neighbouring values that are nearly the same cost little more than one of them.
        let alike = Dictionary(uniqueKeysWithValues: (1...50).map { (Int64($0), Data((String(repeating: "the same line of text\n", count: 40) + "\($0)").utf8)) })
        #expect(try ValueBlock(values: alike).data.count < 2_000)
    }

    @Test func bytesThatAreNotABlockAreRefused() throws {
        let data = try ValueBlock(values: [1: Data("one".utf8)]).data
        #expect(throws: ValueBlock.FormatError.self) { try ValueBlock(data: Data()) }
        #expect(throws: ValueBlock.FormatError.self) { try ValueBlock(data: Data([9]) + data.dropFirst()) }
        #expect(throws: ValueBlock.FormatError.self) { try ValueBlock(data: data.prefix(data.count / 2)) }
    }

    /// Rows keep their values while they are new; once they hold a block's worth, the
    /// oldest are packed, and every reading reads as before.
    @Test(.timeLimit(.minutes(1))) func rowsArePackedOnceTheyHoldABlocksWorth() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await record(1...2, in: library)
        #expect(try database.query("SELECT COUNT(*) FROM passageTextBlock") { $0.integer(0) } == [0])
        #expect(try database.query("SELECT (SELECT COUNT(*) FROM passageText) = (SELECT COUNT(*) FROM passage)") { $0.integer(0) } == [1])

        try await record(3...60, in: library)
        // The values left unpacked hold less than a block, and they are the newest.
        for (owner, column) in [("passage", BlockedColumn.passageText), ("reading", .readingLayout)] {
            #expect(try database.query("SELECT COUNT(*) FROM \(column.blocks)") { $0.integer(0) }.first ?? 0 >= 1)
            #expect(try database.query("SELECT SUM(LENGTH(CAST(\(column.value) AS BLOB))) FROM \(column.recent)") { Int($0.integer(0)) }.first ?? .max < ValueBlock.size)
            #expect(try database.query(
                "SELECT (SELECT MIN(id) FROM \(column.recent)) > (SELECT MAX(firstID) FROM \(column.blocks)), (SELECT MAX(id) FROM \(column.recent)) = (SELECT MAX(id) FROM \(owner))"
            ) { [$0.integer(0), $0.integer(1)] } == [[1, 1]])
        }
        for screen in 1...60 {
            #expect(try await stored(Int64(screen), in: library) == content(screen).reading)
        }
        // A passage in a block is found again by its hash, and is stored once.
        let passageCount = try database.query("SELECT COUNT(*) FROM passage") { $0.integer(0) }
        try await library.insert(FrameRecord(id: 100, date: start.addingTimeInterval(100), chunkID: 1, chunkIndex: 99, windowSpanID: nil))
        try await library.setReading(content(1).reading, forFrame: 100)
        try await library.commit()
        #expect(try database.query("SELECT COUNT(*) FROM passage") { $0.integer(0) } == passageCount)
        let passage = try #require(content(1).reading.passages.first)
        #expect(try await library.passage(hash: passage.hash)?.text == passage.text)
        #expect(try await library.entryTexts(after: 0, upTo: .max, limit: 1).first?.passage == passage.text)

        // The library opened again reads the same.
        try await library.prepareToClose()
        let reopened = try Library(location: location)
        #expect(try await stored(1, in: reopened) == content(1).reading)
        #expect(try await stored(60, in: reopened) == content(60).reading)
    }

    /// What is deleted is taken out of the blocks, and a block with nothing left goes.
    @Test(.timeLimit(.minutes(1))) func deletedRowsLeaveTheirBlocks() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await record(1...60, in: library)
        // A second chunk, which stays.
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(1000)))
        try await library.insert(FrameRecord(id: 200, date: start.addingTimeInterval(1000), chunkID: 2, chunkIndex: 0, windowSpanID: nil))
        // It shows the first screen's first lines again among its own.
        let kept = FrameContent(lines: Array(content(1).lines.prefix(110)) + content(99).lines.prefix(110))
        try await library.setReading(kept.reading, forFrame: 200)
        try await library.sealChunk(id: 1, frameCount: 60, byteCount: 1)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        func blocks(_ column: BlockedColumn) throws -> [(first: Int64, data: Data)] {
            try database.query("SELECT firstID, data FROM \(column.blocks) ORDER BY firstID") { ($0.integer(0), $0.data(1)) }
        }
        let before = try [BlockedColumn.passageText, .readingLayout].map { try blocks($0) }
        #expect(before.allSatisfy { $0.count >= 1 })

        try await library.purge(before: start.addingTimeInterval(500))
        #expect(try await stored(200, in: library) == kept.reading)
        #expect(try await library.content(forFrame: 1) == nil)
        // No block holds a value of a row that is gone, and no block is empty.
        for (index, (owner, column)) in [("passage", BlockedColumn.passageText), ("reading", .readingLayout)].enumerated() {
            let after = try blocks(column)
            #expect(after.count < before[index].count)
            #expect(after.reduce(0) { $0 + $1.data.count } < before[index].reduce(0) { $0 + $1.data.count })
            for (first, data) in after {
                let block = try ValueBlock(data: data)
                #expect(!block.isEmpty)
                #expect(block.values.keys.min() ?? 0 >= first)
                for row in block.values.keys {
                    #expect(try database.query("SELECT COUNT(*) FROM \(owner) WHERE id = ?", [row]) { $0.integer(0) } == [1])
                }
                #expect(!block.values.values.contains { String(decoding: $0, as: UTF8.self).contains("screen 30 line") })
            }
            #expect(try database.query("SELECT COUNT(*) FROM \(column.recent) WHERE id NOT IN (SELECT id FROM \(owner))") { $0.integer(0) } == [0])
        }

        try await library.deleteAll()
        for table in ["passageText", "passageTextBlock", "readingLayout", "readingLayoutBlock"] {
            #expect(try database.query("SELECT COUNT(*) FROM \(table)") { $0.integer(0) } == [0])
        }
    }

    /// A library stored before blocks has its text and layouts packed when it is opened;
    /// every passage keeps its identifier and its hash, and every reading reads as before.
    @Test(.timeLimit(.minutes(1))) func aLibraryStoredBeforeBlocksIsPacked() async throws {
        let location = makeLocation()
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        var before: [(id: Int64, hash: Data, text: String)] = []
        var uses: [[Int64]] = []
        var readings: [String] = []
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, from: 0, to: 29, device: .current)
            try database.run("INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, frameCount, isSealed) VALUES (1, '1.mov', 1, 10, 10, ?, 60, 1)", start)
            // A description, with parts that are in no entry, and readings of recognized text in its document.
            try database.run("INSERT INTO reading (id, hash, source) VALUES (1, ?, 'window')", Data(repeating: 1, count: 16))
            try database.run("INSERT INTO passage (id, hash, text) VALUES (1, ?, 'Notes')", TextReading.Passage(part: .title, text: "Notes").hash)
            try database.run("INSERT INTO readingPassage (readingID, position, passageID, part) VALUES (1, 0, 1, 0)")
            try database.run("INSERT INTO entry (id, descriptionID) VALUES (1, 1)")
            var passageID: Int64 = 1
            for screen in 1...60 {
                let reading = content(screen).reading
                let readingID = Int64(screen + 1)
                try database.run(
                    "INSERT INTO reading (id, hash, source, layout, descriptionID) VALUES (?, ?, 'recognition', ?, 1)",
                    readingID, Data([UInt8(screen)] + [UInt8](repeating: 2, count: 15)), reading.layout
                )
                for (position, passage) in reading.passages.enumerated() {
                    passageID += 1
                    try database.run("INSERT INTO passage (id, hash, text) VALUES (?, ?, ?)", passageID, passage.hash, passage.text)
                    try database.run("INSERT INTO entry (id, passageID, descriptionID) VALUES (?, ?, 1)", passageID, passageID)
                    try database.run(
                        "INSERT INTO readingPassage (readingID, position, passageID, part, entryID) VALUES (?, ?, ?, ?, ?)",
                        readingID, position, passageID, passage.part.rawValue, passageID
                    )
                }
                try database.run(
                    "INSERT INTO frame (id, date, chunkID, chunkIndex, readingID, textState) VALUES (?, ?, 1, ?, ?, 1)",
                    screen, start.addingTimeInterval(Double(screen)), screen - 1, readingID
                )
            }
            // The last passage was deleted: its identifier is not given again.
            try database.run("INSERT INTO passage (id, hash, text) VALUES (?, ?, 'gone')", passageID + 1, Data(repeating: 9, count: 16))
            try database.run("DELETE FROM passage WHERE id = ?", passageID + 1)
            before = try database.query("SELECT id, hash, text FROM passage ORDER BY id") { ($0.integer(0), $0.data(1), $0.text(2)) }
            readings = try database.query("SELECT id, source, descriptionID FROM reading ORDER BY id") { "\($0.integer(0)) \($0.text(1)) \($0.optionalInteger(2) ?? 0)" }
            uses = try database.query("SELECT readingID, position, passageID, part, entryID FROM readingPassage ORDER BY 1, 2") { row in
                (0..<5).map { row.isNull($0) ? -1 : row.integer($0) }
            }
        }

        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [Library.schemaVersion])
        #expect(try database.query("PRAGMA foreign_key_check") { _ in true }.isEmpty)
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
        #expect(try database.query("SELECT COUNT(*) FROM passageTextBlock") { $0.integer(0) }.first ?? 0 >= 2)
        #expect(try database.query("SELECT COUNT(*) FROM readingLayoutBlock") { $0.integer(0) }.first ?? 0 >= 1)
        #expect(try database.query("SELECT name FROM pragma_table_info('passage')") { $0.text(0) } == ["id", "hash"])
        #expect(try database.query("SELECT name FROM pragma_table_info('reading')") { $0.text(0) } == ["id", "hash", "source", "descriptionID"])
        #expect(try database.query("SELECT id, source, descriptionID FROM reading ORDER BY id") { "\($0.integer(0)) \($0.text(1)) \($0.optionalInteger(2) ?? 0)" } == readings)
        #expect(try database.query("SELECT id, hash FROM passage ORDER BY id") { [Data(String($0.integer(0)).utf8), $0.data(1)] } == before.map { [Data(String($0.id).utf8), $0.hash] })
        let texts = try await library.passages(identifiers: before.map(\.id))
        #expect(texts.sorted { $0.id < $1.id }.map(\.text) == before.map(\.text))
        #expect(try database.query("SELECT readingID, position, passageID, part, entryID FROM readingPassage ORDER BY 1, 2") { row in
            (0..<5).map { row.isNull($0) ? -1 : row.integer($0) }
        } == uses)
        #expect(try database.query("SELECT name FROM sqlite_master WHERE tbl_name = 'readingPassage' AND type = 'index' AND name NOT LIKE 'sqlite_%' ORDER BY name") { $0.text(0) }
            == ["readingPassage_entryID", "readingPassage_passageWithoutEntry"])
        for screen in 1...60 {
            #expect(try await stored(Int64(screen), in: library) == content(screen).reading)
        }
        // A passage is found by its hash with the readings that hold it: through its entries,
        // and as a part of a description.
        #expect(try await library.passage(hash: before[1].hash)?.firstDate == start.addingTimeInterval(1))
        #expect(try await library.passage(hash: before[0].hash)?.text == "Notes")
        // The next passage takes an identifier that no passage has had.
        try await library.insert(FrameRecord(id: 100, date: start.addingTimeInterval(100), chunkID: 1, chunkIndex: 99, windowSpanID: nil))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "new text")]), forFrame: 100)
        try await library.commit()
        #expect(try database.query("SELECT id FROM passageText WHERE text = 'new text'") { $0.integer(0) } == [before.last!.id + 2])
        // A purge deletes passages without the constraint that the uses had on them.
        try await library.purge(before: start.addingTimeInterval(1000))
        for table in ["passage", "passageText", "passageTextBlock", "readingLayoutBlock"] {
            #expect(try database.query("SELECT COUNT(*) FROM \(table)") { $0.integer(0) } == [0])
        }
    }

    /// A UUID made for a span begins with its time, so those made later sort later.
    @Test func timeOrderedUUIDsSortByTime() {
        let earlier = UUID.timeOrdered(at: Date(timeIntervalSince1970: 1_796_000_000))
        let later = UUID.timeOrdered(at: Date(timeIntervalSince1970: 1_796_000_000.002))
        func bytes(_ uuid: UUID) -> [UInt8] { withUnsafeBytes(of: uuid.uuid) { Array($0) } }
        #expect(bytes(earlier).lexicographicallyPrecedes(bytes(later)))
        #expect(Array(bytes(earlier).prefix(6)) == [0x01, 0xA2, 0x29, 0xF1, 0x28, 0x00])
        // Version 7, in the variant of RFC 9562.
        #expect(bytes(earlier)[6] >> 4 == 7)
        #expect(bytes(earlier)[8] >> 6 == 0b10)
        #expect(UUID.timeOrdered() != UUID.timeOrdered())
        #expect(SpanRecord(kind: "k", deviceID: 1, startDate: Date(), endDate: nil, resolution: 0, identifier: nil, value: "{}", source: "s").uuid.uuid.6 >> 4 == 7)
    }
}
