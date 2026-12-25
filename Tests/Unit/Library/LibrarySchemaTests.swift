import CryptoKit
import Foundation
import zlib
import Testing
@testable import App

/// Which libraries a build opens: those that have had its own migrations or the first of
/// them, never one that had a migration this build does not have.
@Suite(.temporaryFolder)
struct LibrarySchemaTests {
    /// A library from before the migrations were named, with a version above this build's
    /// last migration, was migrated by a newer build: it is refused before anything is written
    /// to it, and the error says why in the words the alert shows.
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
            guard case Library.MigrationError.unknownMigrations = error else { return false }
            return (error as? any LocalizedError)?.recoverySuggestion
                == "The library is from a newer version of \(LocalizedText.appName). Install the latest version of \(LocalizedText.appName) to open it."
        }

        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [newer])
        #expect(try database.query("SELECT name FROM sqlite_master") { $0.text(0) } == ["future"])
        #expect(try database.query("PRAGMA journal_mode") { $0.text(0) } == ["delete"])
    }

    /// A library that had a migration this build does not have, as a build of other changes
    /// makes one, is refused before anything is written to it, though it has had as many
    /// migrations as this build has; so is one whose version counts a migration its names do
    /// not hold, as a build from before the names were kept would leave it.
    @Test(arguments: [
        ("UPDATE migration SET name = 'otherChange' WHERE position = \(Library.schemaVersion)", ["otherChange"]),
        ("PRAGMA user_version = \(Library.schemaVersion + 1)", ["schema version \(Library.schemaVersion + 1)"]),
    ])
    func aLibraryMigratedByAnotherBuildIsNotOpened(change: String, named: [String]) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try await Library(location: location).close()
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try database.execute("PRAGMA journal_mode = DELETE; \(change)")
        }
        try FileManager.default.removeItem(at: location.chunksDirectory)
        let before = try Data(contentsOf: location.databaseURL)

        #expect {
            _ = try Library(location: location)
        } throws: { error in
            guard case Library.MigrationError.unknownMigrations(let names) = error else { return false }
            return names == named
        }
        #expect(try Data(contentsOf: location.databaseURL) == before)
        #expect(!FileManager.default.fileExists(atPath: location.chunksDirectory.path))
    }

    /// A crash can leave the newest migration only in the write-ahead log.
    /// Refusing the library must not move that log into the database on close.
    @Test(arguments: [false, true])
    func refusingANewerLibraryLeavesItsDatabaseAndLogIntact(interrupted: Bool) throws {
        let manager = FileManager.default
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library #1 ? 50% \(UUID())"))
        try manager.createDirectory(at: location.directory, withIntermediateDirectories: true)
        let file = location.databaseURL
        let log = URL(filePath: file.path + "-wal")
        let scratch = location.directory.appending(path: "source")
        do {
            let source = try SQLiteDatabase(url: scratch)
            try source.execute("""
                PRAGMA journal_mode = WAL;
                CREATE TABLE migration (position INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                INSERT INTO migration VALUES (1, 'recordings');
                PRAGMA user_version = 1;
                PRAGMA wal_checkpoint(TRUNCATE);
                UPDATE migration SET name = 'later';
                """)
            if !interrupted { try source.checkpoint(.truncate) }
            try manager.copyItem(at: scratch, to: file)
            if interrupted { try manager.copyItem(at: URL(filePath: scratch.path + "-wal"), to: log) }
            withExtendedLifetime(source) {}
        }
        let databaseBefore = try Data(contentsOf: file)
        let logBefore = interrupted ? try Data(contentsOf: log) : nil
        let device = DeviceIdentity(identifier: "TEST", model: "Test1,1")
        for _ in 0..<2 {
            #expect {
                _ = try Library(location: location, device: device)
            } throws: { error in
                guard case Library.MigrationError.unknownMigrations(["later"]) = error else { return false }
                return true
            }
            #expect(try Data(contentsOf: file) == databaseBefore)
            #expect((try? Data(contentsOf: log)) == logBefore)
            #expect(!manager.fileExists(atPath: location.chunksDirectory.path))
        }
    }

    /// The main file may already contain the pages of an uncommitted
    /// change. SQLite has to undo that change before reading the names.
    @Test(arguments: [false, true])
    func anInterruptedTransactionIsRolledBackBeforeCheckingMigrations(newer: Bool) async throws {
        let manager = FileManager.default
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Rollback-\(UUID())"))
        let source = LibraryLocation(directory: location.directory.appending(path: "Source"))
        let device = DeviceIdentity(identifier: "TEST", model: "Test1,1")
        try await Library(location: source, device: device).close()
        let writer = try SQLiteDatabase(url: source.databaseURL)
        try writer.execute("""
            PRAGMA journal_mode = DELETE;
            PRAGMA synchronous = FULL;
            PRAGMA cache_size = 3;
            PRAGMA cache_spill = 3;
            CREATE TABLE extra (value BLOB);
            WITH RECURSIVE rows(n) AS (VALUES (1) UNION ALL SELECT n+1 FROM rows WHERE n<80)
            INSERT INTO extra SELECT zeroblob(16384) FROM rows;
            """)
        if newer { try writer.execute("UPDATE migration SET name = 'later' WHERE position = 1") }
        try writer.execute("""
            BEGIN IMMEDIATE;
            UPDATE migration SET name = 'uncommitted' WHERE position = 1;
            UPDATE extra SET value = randomblob(16384);
            """)
        for suffix in ["", "-journal"] {
            try manager.copyItem(atPath: source.databaseURL.path + suffix, toPath: location.databaseURL.path + suffix)
        }
        try writer.execute("ROLLBACK")
        #expect(try Data(contentsOf: location.databaseURL).range(of: Data("uncommitted".utf8)) != nil)

        if newer {
            #expect {
                _ = try Library(location: location, device: device)
            } throws: { error in
                guard case Library.MigrationError.unknownMigrations(["later"]) = error else { return false }
                return true
            }
            #expect(!manager.fileExists(atPath: location.chunksDirectory.path))
        } else {
            try await Library(location: location, device: device).close()
        }
        #expect(!manager.fileExists(atPath: location.databaseURL.path + "-journal"))
    }

    /// A library from before the migrations were named counts the migrations it had in its
    /// version: it is given their names, in order, and the migrations after them.
    @Test func aLibraryOfNumberedMigrationsIsGivenTheirNames() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "playsLeftOutByEndDropped", device: .current)
            try database.execute("DROP TABLE migration")
            #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [44])
        }

        try await Library(location: location).close()
        let database = try SQLiteDatabase(url: location.databaseURL)
        let names = try database.query("SELECT name FROM migration ORDER BY position") { $0.text(0) }
        #expect(names.count == Library.schemaVersion && names.first == "recordings" && names[44] == "logRunEnds")
        #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [Library.schemaVersion])
    }

    @Test func exclusionRulesAreAvailableToImportsOnly() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "importedOfEveryDeviceLeftOutWhilePaused", device: .current)
        }
        let library = try Library(location: location)
        let id = try await library.deviceID(identifier: "TEST", model: "Test1,1")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let rule = SpanRecord(
            kind: SpanRecord.exclusionKind, deviceID: id, startDate: date, endDate: nil, resolution: 0,
            identifier: "com.example.private", value: "{}", source: "ActivityRecorder"
        )
        try await library.insert(rule)
        let database = try SQLiteDatabase.beside(library)
        try Library.defineReportedIdentifier(in: database)
        let sql = try database.query("SELECT sql FROM sqlite_master WHERE name = 'span_importBoundaries'") { $0.text(0) }
        #expect(sql == ["""
            CREATE INDEX span_importBoundaries ON span(deviceID, startDate) WHERE kind = 'appExclusion' OR (
                kind = 'unavailable' AND identifier IN ('reportedActivity', 'nowPlaying') AND json_extract(value, '$.reason') = 'turnedOff'
            )
            """])
        for query in [Library.importBoundaryQuery, Library.resumeExclusionsQuery, Library.resumeSwitchQuery] {
            let plan = try database.query("EXPLAIN QUERY PLAN " + query) { $0.text(3) }
            #expect(plan.contains { $0.contains("SEARCH span USING INDEX span_importBoundaries") })
        }
        for kind in [SpanRecord.appFocusKind, SpanRecord.nowPlayingKind, SpanRecord.focusKind] {
            let plan = try database.query("EXPLAIN QUERY PLAN " + Library.previousStateQuery(kind)) { $0.text(3) }
            #expect(plan.contains { $0.contains("SEARCH span USING INDEX span_\(kind) (deviceID=? AND startDate<?)") })
            #expect(!plan.contains { $0.contains("SCAN span") })
        }
        let boundaries = try await library.importBoundaries(deviceID: id, through: date)
        #expect(boundaries.exclusions(of: "com.example.Private").first?.start == date)
        #expect(try await library.spans(from: date, to: date, kinds: [rule.kind]).isEmpty)
        #expect(try await library.moment(at: date).spans.isEmpty)
        #expect(try await library.span(uuid: rule.uuid) == nil)
        #expect(try await library.date(of: .span(rule.uuid)) == nil)
    }

    /// A library at this build's own version opens as it is.
    @Test func aLibraryOfThisBuildOpens() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try await Library(location: location).close()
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
    @Test func aLibraryOfAnEarlierFileGivesBackItsFreeSpace() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try await Library(location: location).close()
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try database.execute("PRAGMA auto_vacuum = NONE; VACUUM")
            try Self.insertPassages(1_000, into: database)
            try database.execute("DELETE FROM passageText WHERE id > 10; DELETE FROM passage WHERE id > 10")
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

        try await library.purge(before: Date()).requireComplete()

        #expect(try Self.freePages(of: database) == 0)
        #expect(try database.query("SELECT count(*) FROM passage") { $0.integer(0) } == [0])
        let pagesAfter = try database.query("PRAGMA page_count") { $0.integer(0) }.first ?? 0
        #expect(pagesAfter < pagesBefore / 4)
    }

    private static func insertPassages(_ count: Int, into database: SQLiteDatabase) throws {
        try database.transaction {
            for index in 0..<count {
                let text = String(repeating: "passage \(index) ", count: 150)
                try database.run("INSERT INTO passage (hash) VALUES (?)", Data(SHA256.hash(data: Data(text.utf8))))
                try database.run("INSERT INTO passageText (id, text) VALUES (?, ?)", database.lastInsertedRowID, text)
            }
        }
    }

    private static func freePages(of database: SQLiteDatabase) throws -> Int64 {
        try database.query("PRAGMA freelist_count") { $0.integer(0) }.first ?? -1
    }

    /// The one name of what makes the pictures becomes two, in a library whose frames were all looked at, half
    /// of them, or none: with the same files and code nothing is made again, and with another encoder all is.
    @Test(.timeLimit(.minutes(1)), arguments: [0, 1, 2, nil], [false, true])
    func theEncoderAndTheFinderOfPicturesGetNamesOfTheirOwn(lookedAt: Int?, withAnotherEncoder: Bool) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let combined = Provenance(identifier: "pictures", digest: "both", processingVersion: 1).description
        let ranges = VectorRanges.exact(dimension: 2)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "documentApplicationChanges", device: .current)
            // A library that no picture model was installed for has no name.
            if let lookedAt {
                try database.run("INSERT INTO property (name, value) VALUES ('pictureProvenance', ?)", combined)
                try database.run(
                    "INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, frameCount, isSealed) VALUES (1, '1.mov', 1, 10, 10, ?, 2, 1)",
                    Date(timeIntervalSinceReferenceDate: 800_000_000)
                )
                let store = try VectorStore(
                    directory: location.pictureVectorsDirectory.appending(path: combined), format: .rangedBytes, dimension: 2, ranges: ranges
                )
                for id in 1...2 {
                    try database.run(
                        "INSERT INTO frame (id, date, chunkID, chunkIndex, pictureState) VALUES (?, ?, 1, ?, ?)",
                        id, Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(id)), id - 1, id <= lookedAt ? 1 : 0
                    )
                    guard id <= lookedAt else { continue }
                    try database.run("INSERT INTO picture (id, hash) VALUES (?, ?)", id, Data([UInt8(id)]))
                    try database.run("INSERT INTO framePicture (frameID, pictureID, box) VALUES (?, ?, ?)", id, id, Data(count: 8))
                    try store.append([(identifier: Int64(id), vector: ranges.coded([1, 0]))])
                }
                try store.synchronize()
            }
        }
        let library = try Library(location: location)
        let provenance = PictureProvenance(
            vectors: Provenance(identifier: "encoder", digest: "a", processingVersion: 1), regions: Provenance(identifier: "finder", digest: "b", processingVersion: 1),
            sameVectors: withAnotherEncoder ? [] : [combined], sameRegions: [combined]
        )
        // The second time is the next launch.
        for _ in 0..<2 {
            try await library.preparePictures(for: provenance, ranges: ranges)
            let kept = withAnotherEncoder ? 0 : lookedAt ?? 0
            #expect(try await library.pictures(nearestTo: [1, 0], limit: 10).count == kept)
            #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == (lookedAt == nil ? [] : Array([1, 2].dropFirst(kept))))
            let folder = withAnotherEncoder || lookedAt == nil ? provenance.vectors.description : combined
            #expect(try FileManager.default.contentsOfDirectory(atPath: location.pictureVectorsDirectory.path) == [folder])
        }
        try await library.close()
    }

    /// The vectors of pictures stored in their rows move into a store of their own, in half
    /// floats as at that version, and the stores of the passages' vectors move into the folder
    /// of their kind.
    @Test(.timeLimit(.minutes(1))) func vectorsStoredBeforeMoveToFoldersByKind() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let pictures = Provenance(identifier: "pictures", digest: "a", processingVersion: 1)
        let passages = Provenance(identifier: "passages", digest: "b", processingVersion: 1)
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "windowTextByApplication", device: .current)
            try database.run("INSERT INTO property (name, value) VALUES ('pictureProvenance', ?)", pictures.description)
            try database.run(
                "INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, frameCount) VALUES (1, '1.mov', 1, 10, 10, ?, 10)", start
            )
            try database.run("INSERT INTO frame (id, date, chunkID, chunkIndex, pictureState) VALUES (1, ?, 1, 0, 1)", start)
            // Three pictures, of which the last was deleted: its identifier is not given again.
            for (hash, vector) in [(Data([1]), [Float(1), 0]), (Data([2]), [0, 1]), (Data([3]), [0, 1])] {
                let halfFloats = vector.map { Float16($0).bitPattern.littleEndian }.withUnsafeBufferPointer { Data(buffer: $0) }
                try database.run("INSERT INTO picture (hash, vector) VALUES (?, ?)", hash, halfFloats)
            }
            try database.execute("DELETE FROM picture WHERE id = 3")
            for id in [1, 2] { try database.run("INSERT INTO framePicture (frameID, pictureID, box) VALUES (1, ?, ?)", id, Data(count: 8)) }
            // A store of the passages' vectors as it was: in a folder of its own in the vectors'
            // folder, its identifiers in `passages`, and no format in its state.
            let folder = location.vectorsDirectory.appending(path: passages.description)
            do {
                let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 8)
                try store.append([(identifier: 5, vector: VectorStore.quantized([1, 0, 0, 0, 0, 0, 0, 0]))])
                try store.synchronize()
            }
            try FileManager.default.moveItem(at: folder.appending(path: "identifiers"), to: folder.appending(path: "passages"))
            try Data(#"{"version":1,"dimension":8,"count":1,"isChanging":false}"#.utf8).write(to: folder.appending(path: "state"))
        }

        // The entry alone, so that the stores are seen as it leaves them.
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "pictureVectorFiles", device: .current)
        }
        // The folder of the passages' vectors, as it is named at that version.
        let passageVectors = location.vectorsDirectory.appending(path: "Passages").appending(path: passages.description)
        let moved = try VectorStore(directory: passageVectors, format: .signedBytes, dimension: 8)
        #expect(moved.storedIdentifiers == [5])
        #expect(try moved.verify() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: location.vectorsDirectory.path).sorted() == ["Passages", "Pictures"])

        let library = try Library(location: location)
        // The vectors of passages are not those of entries: the next entry removes them.
        #expect(try FileManager.default.contentsOfDirectory(atPath: location.vectorsDirectory.path) == ["Pictures"])
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT name FROM pragma_table_info('picture')") { $0.text(0) } == ["id", "hash"])
        #expect(try database.query("SELECT id, hash FROM picture ORDER BY id") { [Data([UInt8($0.integer(0))]), $0.data(1)] } == [[Data([1]), Data([1])], [Data([2]), Data([2])]])
        #expect(try database.query("SELECT pictureID FROM framePicture ORDER BY pictureID") { $0.integer(0) } == [1, 2])
        #expect(try database.query("SELECT pictureState FROM frame") { $0.integer(0) } == [1])

        // The pictures' store as the entry wrote it: the two pictures' rows, each with its checksum.
        let pictureVectors = location.pictureVectorsDirectory.appending(path: pictures.description)
        let state = try JSONSerialization.jsonObject(with: Data(contentsOf: pictureVectors.appending(path: "state"))) as? [String: Any]
        #expect(state?["format"] as? String == "halfFloats" && state?["count"] as? Int == 2 && state?["dimension"] as? Int == 2)
        let identifiers = try Data(contentsOf: pictureVectors.appending(path: "identifiers"))
        let rows = try Data(contentsOf: pictureVectors.appending(path: "vectors"))
        #expect(identifiers.count == 32 && rows.count == 8)
        for row in 0..<2 {
            let identifier = identifiers.subdata(in: row * 16..<row * 16 + 8)
            let checksum = identifiers.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: row * 16 + 8, as: UInt32.self)) }
            #expect(identifier.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(as: Int64.self)) } == Int64(row + 1))
            #expect(checksum == UInt32(truncatingIfNeeded: crc32(crc32(0, identifier), rows.subdata(in: row * 4..<row * 4 + 4))))
        }

        // Pictures are now stored in ranged bytes: a store of half floats is not read, so its
        // pictures are made again, as a new processing version makes them.
        try await library.preparePictures(for: pictures, ranges: .exact(dimension: 2))
        #expect(try database.query("SELECT pictureState FROM frame") { $0.integer(0) } == [0])
        #expect(try database.query("SELECT COUNT(*) FROM picture") { $0.integer(0) } == [0])
        try await library.setPictures([FramePicture(hash: Data([4]), vector: VectorRanges.exact(dimension: 2).coded([1, 0]), box: CGRect(x: 0, y: 0, width: 1, height: 1))], forFrame: 1)
        #expect(try await library.pictures(nearestTo: [1, 0], limit: 10).map(\.cosine) == [1])
    }

    /// The looks saved before names were keep their icon and color with no name, and the
    /// records of an app are found through the index of their table.
    @Test(.timeLimit(.minutes(1))) func looksSavedBeforeNamesAreKept() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "handlesNotByContact", device: .current)
            try database.run(
                "INSERT INTO application (bundleID, icon, red, green, blue) VALUES ('com.example.app', ?, 0.1, 0.2, 0.3)", Data([1])
            )
            try Library.migrate(database, at: location, through: "applicationsOfEveryDevice", device: .current)
        }
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT bundleID, name IS NULL, red FROM application") { [$0.text(0), "\($0.integer(1))", "\($0.double(2))"] }
            == [["com.example.app", "1", "0.1"]])
        for table in ["span", "event"] {
            let plan = try database.query("EXPLAIN QUERY PLAN SELECT 1 FROM \(table) WHERE json_extract(value, '$.bundleID') = 'a'") { $0.text(3) }
            #expect(plan.contains { $0.contains("\(table)_bundleID") })
        }
    }

    /// The markers added before the table had their name are kept under it.
    @Test(.timeLimit(.minutes(1))) func markersAddedBeforeTheirNameAreKept() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "applicationsOfEveryDevice", device: .current)
            try database.run("INSERT INTO star (date) VALUES (?)", date)
            try Library.migrate(database, at: location, through: "markers", device: .current)
        }
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT date FROM marker") { $0.date(0) } == [date])
        #expect(try database.query("SELECT name FROM sqlite_schema WHERE name = 'star'") { $0.text(0) }.isEmpty)
    }

    /// What played before its title, artist and album were text of their own becomes found by
    /// them; a play with none of them is left as it was.
    @Test(.timeLimit(.minutes(1))) func playsStoredBeforeAreFoundByWhatPlayed() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let titled = StateReading.encoded(NowPlayingValue(bundleID: "com.apple.Music", title: "Harbour Lights", artist: "The Moorings"))
        let untitled = StateReading.encoded(NowPlayingValue(bundleID: "com.apple.TV"))
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "markers", device: .current)
            for (id, value) in [(1, titled), (2, untitled)] {
                try database.run(
                    "INSERT INTO span (id, kind, deviceID, startDate, resolution, value, source, uuid) VALUES (?, 'nowPlaying', (SELECT MIN(id) FROM device), 0, 0, ?, 'Biome.Media.NowPlaying', ?)",
                    Int64(id), value, UUID().uuidString
                )
            }
            try Library.migrate(database, at: location, through: "artwork", device: .current)
        }
        let library = try Library(location: location)
        let values = try await library.spans(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 10), kinds: [SpanRecord.nowPlayingKind])
            .map { try JSONDecoder().decode(NowPlayingValue.self, from: Data($0.value.utf8)) }
        let reading = try #require(values.first?.reading)
        #expect(try await library.reading(id: reading)?.passages.map(\.text) == ["Harbour Lights\nThe Moorings"])
        #expect(values.last?.reading == nil)
    }

    /// The spans of sound in use stored before they named the app get the app as it was
    /// read then, where the library knows an app by that identifier from a record other
    /// than what played, which names the media service's client.
    @Test(.timeLimit(.minutes(1))) func soundInUseStoredBeforeGetsItsApp() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "artwork", device: .current)
            try database.run("INSERT INTO device (id, identifier, model) VALUES (9, 'THIS', 'Test1,1')")
            for (kind, value) in [
                ("window", #"{"bundleID":"com.example.music"}"#), ("window", #"{"bundleID":"com.example.browser"}"#),
                ("nowPlaying", #"{"bundleID":"com.apple.WebKit.GPU","parentBundleID":"com.apple.Safari"}"#),
            ] {
                try database.run(
                    "INSERT INTO span (kind, deviceID, startDate, resolution, identifier, value, source) VALUES (?, 9, ?, 0, '1', ?, 'test')",
                    kind, date, value
                )
            }
            for (kind, holder) in [
                ("audioOutputInUse", "com.example.music"), ("audioInputInUse", "com.example.browser.helper"),
                ("audioOutputInUse", "com.apple.WebKit.GPU"), ("audioOutputInUse", "systemsoundserverd"),
            ] {
                try database.run(
                    "INSERT INTO span (kind, deviceID, startDate, resolution, identifier, value, source) VALUES (?, 9, ?, 0, ?, ?, 'test')",
                    kind, date, holder, #"{"processName":"\#(holder)"}"#
                )
            }
            try Library.migrate(database, at: location, through: "soundApplications", device: .current)
        }
        let database = try SQLiteDatabase(url: location.databaseURL)
        let apps = try database.query(
            "SELECT identifier, json_extract(value, '$.bundleID'), json_extract(value, '$.processName') FROM span WHERE kind LIKE 'audio%' ORDER BY id"
        ) { [$0.text(0), $0.optionalText(1) ?? "-", $0.text(2)] }
        #expect(apps == [
            ["com.example.music", "com.example.music", "com.example.music"],
            ["com.example.browser.helper", "com.example.browser", "com.example.browser.helper"],
            ["com.apple.WebKit.GPU", "-", "com.apple.WebKit.GPU"],
            ["systemsoundserverd", "-", "systemsoundserverd"],
        ])
    }

    /// A library of the form before requests to delete recordings, with sounds ended and open and
    /// states of their use, gets the R*Tree of sounds by time: every sound in it from its start to
    /// its end, an open one to the end of all time, and nothing else changed.
    @Test(.timeLimit(.minutes(1))) func soundsStoredBeforeAreFoundByTime() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000).timeIntervalSince1970
        let tables: [String]
        let before: [Int64]
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "windowsInTheDateIndex", device: .current)
            try database.execute("""
                INSERT INTO device (id, identifier, model) VALUES (9, 'THIS', 'Test1,1');
                INSERT INTO fileToRemove (path) VALUES ('Sounds/gone.m4a');
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000)
                INSERT INTO soundFile (id, relativePath, byteCount) SELECT i, 'Sounds/' || i || '.m4a', 1000 FROM n;
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000)
                INSERT INTO sound (id, fileID, trackIndex, track, startDate, endDate)
                SELECT i, i, 0, 'microphone', \(start) + i * 20.123, CASE WHEN i % 1000 = 0 THEN NULL ELSE \(start) + i * 20.123 + (i % 7) * 3600 + 10.5 END FROM n;
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000)
                INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source)
                SELECT 'audioInputInUse', 9, \(start) + i * 20.123 + 2, \(start) + i * 20.123 + 4, 0, '1', '{"bundleID":"com.example.call"}', 'test' FROM n;
                """)
            tables = try database.query("SELECT name FROM sqlite_schema WHERE type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL%' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '%Time_%' ORDER BY name") { $0.text(0) }
            before = try tables.map { table in try database.query("SELECT COUNT(*) FROM \"\(table)\"") { $0.integer(0) }.first ?? -1 }
            try Library.migrate(database, at: location, through: "deletionRequests", device: .current)
        }
        let database = try SQLiteDatabase(url: location.databaseURL)
        // Every table keeps its rows; the list of migrations gains this one.
        let after = try tables.map { table in try database.query("SELECT COUNT(*) FROM \"\(table)\"") { $0.integer(0) }.first ?? -1 }
        let changed = zip(tables, zip(before, after)).filter { $0.1.0 != $0.1.1 }.map { "\($0.0) \($0.1.0) → \($0.1.1)" }
        let migrations = try #require(tables.firstIndex(of: "migration"))
        #expect(changed == ["migration \(before[migrations]) → \(before[migrations] + 1)"], "\(changed)")
        #expect(before[tables.firstIndex(of: "sound")!] == 3000 && before[tables.firstIndex(of: "span")!] == 3000)
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
        #expect(try database.query("SELECT COUNT(*) FROM soundTime") { $0.integer(0) } == [3000])
        // The R*Tree holds 32-bit numbers rounded outward: each sound lies within its box, and
        // the box is no more than a step of those numbers wider.
        let boxes = try database.query(
            """
            SELECT sound.startDate - held.startDate, COALESCE(held.endDate - sound.endDate, -1), held.endDate
            FROM sound LEFT JOIN soundTime AS held ON held.id = sound.id ORDER BY sound.id
            """
        ) { [$0.double(0), $0.double(1), $0.double(2)] }
        #expect(boxes.count == 3000)
        let step = 256.0
        #expect(boxes.allSatisfy { $0[0] >= 0 && $0[0] <= step }, "\(boxes.first { !($0[0] >= 0 && $0[0] <= step) } ?? [])")
        let ended = boxes.enumerated().filter { ($0.offset + 1) % 1000 != 0 }.map(\.element)
        let open = boxes.enumerated().filter { ($0.offset + 1) % 1000 == 0 }.map(\.element)
        #expect(ended.allSatisfy { $0[1] >= 0 && $0[1] <= step })
        #expect(open.count == 3 && open.allSatisfy { $0[2] >= 1e37 })
        try Library.defineSoundUseOfApps(in: database)
        let plan = try database.query(
            "EXPLAIN QUERY PLAN SELECT sound.id FROM sound WHERE sound.track = 'microphone' AND \(Library.isSoundDuringUse(ofApps: "?1", kinds: [AudioStateSource.inputUseKind], before: "?2"))",
            [#"["com.example.call"]"#, Date()]
        ) { $0.text(3) }
        #expect(plan.contains { $0.contains("SCAN held VIRTUAL TABLE INDEX 2:") }, "\(plan)")
        #expect(!plan.contains { $0.contains("SCAN heard") || $0.contains("SCAN sound") }, "\(plan)")
        let heard = try database.query(
            "SELECT COUNT(*) FROM sound WHERE sound.track = 'microphone' AND \(Library.isSoundDuringUse(ofApps: "?1", kinds: [AudioStateSource.inputUseKind], before: "?2"))",
            [#"["com.example.call"]"#, Date()]
        ) { $0.integer(0) }
        #expect(heard == [3000])
    }

    /// A stretch the log was not written that began at a checkpoint begins at the last thing
    /// the run before wrote, and the spans the run left open end there. What the next run
    /// wrote before its log began is told apart by the order of the rows: a span stored after
    /// the stretch, a frame of a window stored after it, and a frame without a window or an
    /// event past the checkpoint's resolution are the next run's, and a frame of the next run
    /// ends the stretch. A pause the run left open is kept as it was, a stretch already stored
    /// is never one of the run's spans, a stretch is a pause when the run ended paused and the
    /// next began paused, and a span of what played left open ends with its run.
    @Test(.timeLimit(.minutes(1))) func aRunThatEndedWithoutClosingRanUntilTheLastThingItWrote() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LibrarySchemaTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let notRunning = #"{"reason":"notRunning"}"#, paused = #"{"reason":"paused"}"#
        let recorder = "ActivityRecorder", helper = NowPlayingSource.Method.helper.rawValue
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "playsLeftOutByEndDropped", device: .current)
            try database.run("INSERT INTO device (id, identifier, model) VALUES (9, 'THIS', 'Test1,1')")
            let rows: [(id: Int64, kind: String, identifier: String, start: Double, end: Double?, resolution: Double, value: String, source: String)] = [
                // The run wrote a frame after its checkpoint; the next run's frame came before its log.
                (1, "window", "1", 0, 100, 60, "{}", recorder), (2, "unavailable", "activity", 100, 1000, 60, notRunning, recorder),
                (3, "unavailable", "activity", 2000, 2010, 0, notRunning, recorder),
                // A pause the run left open.
                (4, "unavailable", "activity", 3000, 3100, 60, paused, recorder), (5, "unavailable", "activity", 3100, 4000, 60, notRunning, recorder),
                // A run that ended within a minute of its launch, which was its first checkpoint.
                (6, "unavailable", "activity", 5000, 6000, 60, notRunning, recorder), (7, "unavailable", "activity", 6000, 7000, 60, notRunning, recorder),
                // A pause begun after the checkpoint, and the next run began paused.
                (8, "unavailable", "activity", 8020, 8020, 60, paused, recorder), (9, "unavailable", "activity", 8000, 9000, 60, notRunning, recorder),
                (10, "unavailable", "activity", 9000, 9500, 0, paused, recorder),
                // The next run's window, dated back, and its frame, before its log began.
                (11, "unavailable", "activity", 10000, 11000, 60, notRunning, recorder), (12, "window", "2", 10040, 11500, 0, "{}", recorder),
                // A track that began after the checkpoint and was left open.
                (13, "nowPlaying", "3", 12010, nil, 0, "{}", helper), (14, "unavailable", "activity", 12000, 13000, 60, notRunning, recorder),
            ]
            for (id, kind, identifier, start, end, resolution, value, source) in rows {
                try database.run(
                    "INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid) VALUES (?, ?, 9, ?, ?, ?, ?, ?, ?, ?)",
                    id, kind, start, end, resolution, identifier, value, source, UUID().uuidString
                )
            }
            try database.run("INSERT INTO chunk (id, relativePath, displayID, width, height, startDate) VALUES (1, '1.mov', 1, 10, 10, 0)")
            let frames: [(date: Double, window: Int64?)] = [(130, nil), (990, nil), (2005, nil), (3050, nil), (10010, nil), (10040, 12)]
            for (index, frame) in frames.enumerated() {
                try database.run(
                    "INSERT INTO frame (date, chunkID, chunkIndex, windowSpanID) VALUES (?, 1, ?, ?)", frame.date, Int64(index), frame.window
                )
            }
            try database.run("INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES ('test', 9, 6015, NULL, '{}', ?)", recorder)
            try Library.migrate(database, at: location, through: "logRunEnds", device: .current)
        }
        let database = try SQLiteDatabase(url: location.databaseURL)
        let spans = try database.query("SELECT startDate, endDate, resolution FROM span ORDER BY id") { [$0.double(0), $0.double(1), $0.double(2)] }
        #expect(spans == [
            [0, 130, 30], [130, 990, 30], [2000, 2005, 0], [3000, 3100, 60], [3100, 4000, 60], [5000, 6000, 60], [6015, 7000, 45],
            [8020, 8020, 60], [8020, 9000, 40], [9000, 9500, 0], [10010, 10040, 50], [10040, 11500, 0], [12010, 12010, 50], [12010, 13000, 50],
        ])
        // Each stretch the app did not run names the app that keeps the library; a pause names none.
        let named = StateReading.encoded(ActivityRecorder.NotRunningValue(application: .current))
        #expect(try database.query("SELECT value FROM span WHERE kind = 'unavailable' ORDER BY id") { $0.text(0) } == [
            named, named, paused, named, named, named, paused, paused, paused, named, named,
        ])
    }
}

/// The CRC-32 of `data` after `value`, as zlib computes it.
private func crc32(_ value: UInt, _ data: Data) -> UInt {
    data.withUnsafeBytes { UInt(zlib.crc32(uLong(value), $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))) }
}
