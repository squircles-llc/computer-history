import CoreGraphics
import Foundation
import Testing
@testable import App

/// What search ranks: a passage in the document it was read in, and a document's
/// description by itself.
@Suite(.temporaryFolder)
struct SearchEntryTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A library with one sealed chunk, ready for frames.
    private func makeLibrary(
        frameCount: Int = 100, commitInterval: Duration? = Library.standardCommitInterval
    ) async throws -> (library: Library, location: LibraryLocation) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SearchEntryTests-\(UUID().uuidString)"))
        let library = try Library(location: location, commitInterval: commitInterval)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: frameCount, byteCount: 0)
        return (library, location)
    }

    private func date(_ minutes: Double) -> Date {
        start.addingTimeInterval(minutes * 60)
    }

    /// Records a window in front from `minutes` on, under `id`.
    private func open(_ id: Int64, in library: Library, minutes: Double, until end: Double? = nil, app: String = "editor", title: String?) async throws {
        try await library.insert(frontWindow(
            id: id, bundleID: app, appName: app, windowTitle: title, url: nil, displayID: 1, startDate: date(minutes),
            endDate: end.map(date)
        ))
    }

    /// Records one frame of a window, `minutes` after the start, that shows `text` in that window.
    private func record(_ id: Int64, in library: Library, minutes: Double, window: Int64, text: String) async throws {
        try await library.insert(FrameRecord(id: id, date: date(minutes), chunkID: 1, chunkIndex: Int(id), windowSpanID: window))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: id)
    }

    private func found(_ text: String, in library: Library) async throws -> [Int64] {
        try await library.search(SearchQuery(text: text)).compactMap(\.frame?.id)
    }

    /// Counts rows through a connection of its own, which sees what the library has committed.
    private func count(_ table: String, of library: Library, at location: LibraryLocation) async throws -> Int64 {
        try await library.commit()
        return try SQLiteDatabase(url: location.databaseURL).query("SELECT COUNT(*) FROM \(table)") { $0.integer(0) }.first ?? -1
    }

    @Test(.timeLimit(.minutes(1))) func replacingTextPreservesSharedReadingsUntilTheirLastFrameChanges() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Field Notes")
        try await record(1, in: library, minutes: 1, window: 1, text: "albatross")
        try await record(2, in: library, minutes: 2, window: 1, text: "albatross")
        let replacement = TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "sandpiper")])
        try await library.setReading(replacement, forFrame: 1)
        try await library.commit()
        #expect(try await found("albatross", in: library) == [2])
        #expect(try await found("sandpiper", in: library) == [1])
        #expect(try await count("entry WHERE passageID IS NOT NULL", of: library, at: location) == 2)

        try await library.setNoText(forFrame: 2)
        try await library.commit()
        #expect(try await library.pendingEntryRemoval() != nil)
        #expect(try await count("entry WHERE passageID IS NOT NULL", of: library, at: location) == 1)
        #expect(try await found("albatross", in: library).isEmpty)
        #expect(try await found("sandpiper", in: library) == [1])
        // Storing the old words again has to work after the hash indexes lost them.
        try await record(3, in: library, minutes: 3, window: 1, text: "albatross")
        #expect(try await found("albatross", in: library) == [3])
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
        #expect(try database.query("PRAGMA foreign_key_check") { $0.text(0) }.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aReplacementKeepsTextHeldByASpanAndPassagesSharedWithOtherDocuments() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, until: 10, title: "Library")
        try await open(2, in: library, minutes: 10, title: "Index")
        let id = try await library.deviceID(identifier: "test-device", model: "Test")
        let content = WindowContentValue(bundleID: "editor", reading: nil, elementCount: 1, isTruncated: nil)
        let text = TextReading(windowLines: ["oystercatcher"])
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: id, startDate: date(1), endDate: date(2), resolution: 5,
            identifier: nil, value: StateReading.encoded(content), source: "test"
        ), text: text)
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        let shared = try #require(try await library.setReading(text, forFrame: 1))
        try await record(2, in: library, minutes: 2, window: 1, text: "curlew")
        try await record(3, in: library, minutes: 11, window: 2, text: "curlew")
        try await library.commit()
        try await library.setNoText(forFrame: 1)
        try await library.setNoText(forFrame: 2)
        try await library.commit()
        #expect(try await library.reading(id: shared) == text)
        #expect(try await count("entry WHERE passageID IS NOT NULL", of: library, at: location) == 2)
        #expect(try await found("curlew", in: library) == [3])
        #expect(try await count("passage", of: library, at: location) == 4)
    }

    /// A window's own text holds the whole page; a picture shows a part of it. The moment
    /// found in the page's text is shown where a picture of that visit shows the words.
    @Test(.timeLimit(.minutes(1))) func textOfAWholePageIsShownWhereThePageShowedTheWords() async throws {
        let (library, _) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, until: 10, title: "Almanac")
        let id = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: id, startDate: date(1), endDate: date(9), resolution: 5,
            identifier: nil, value: StateReading.encoded(WindowContentValue(bundleID: "editor", reading: nil, elementCount: 1, isTruncated: nil)), source: "test"
        ), text: TextReading(windowLines: ["spring tides at the harbor", "oystercatchers nest on the dunes"]))
        try await record(1, in: library, minutes: 2, window: 1, text: "spring tides at the harbor")
        try await record(2, in: library, minutes: 4, window: 1, text: "table of contents")
        try await library.commit()
        // The page's text and the first picture lead to the same screen, the one that shows the words.
        #expect(try await found("harbor tides", in: library) == [1])
        // No picture shows these words: the latest picture of the page stands for them.
        #expect(try await found("oystercatchers dunes", in: library) == [2])
    }

    @Test(.timeLimit(.minutes(1))) func replacingTheLastChildRemovesAnUnreferencedDescriptionAndInvalidatesItsEntries() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Marsh")
        try await record(1, in: library, minutes: 1, window: 1, text: "heron")
        try await library.commit()
        // Only the reading still names the document.
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("UPDATE frame SET windowSpanID = NULL; DELETE FROM span WHERE id = 1;")
        try await library.setNoText(forFrame: 1)
        try await library.commit()
        #expect(try await library.pendingEntryRemoval() != nil)
        #expect(try await count("entry", of: library, at: location) == 0)
        #expect(try await count("reading", of: library, at: location) == 0)
        #expect(try await count("passage", of: library, at: location) == 0)
        #expect(try database.query("PRAGMA foreign_key_check") { $0.text(0) }.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedCleanupPreservesNewFramesAndRetriesTheDeletion() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Birds")
        try await record(1, in: library, minutes: 1, window: 1, text: "plover")
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        // Fail at COMMIT, after the caches and the entry removal count changed.
        let prior = try await library.entryMarks()
        try database.execute(
            """
            CREATE TABLE trap (chunkID INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER refuse AFTER DELETE ON passage BEGIN INSERT INTO trap (chunkID) VALUES (-1); END;
            """
        )
        try await library.setNoText(forFrame: 1)
        try await record(2, in: library, minutes: 2, window: 1, text: "lapwing")
        try await library.commit()
        #expect(try database.query("SELECT id FROM frame WHERE readingID IS NOT NULL") { $0.integer(0) } == [2])
        #expect(try await count("passage", of: library, at: location) == 3)
        #expect(try await library.pendingEntryRemoval() == nil)
        #expect(try await library.entryMarks().removalCount == prior.removalCount)
        #expect(try await found("lapwing", in: library) == [2])
        // A failed capture commit must not discard the previous cleanup request.
        try database.execute(
            """
            DROP TRIGGER refuse;
            CREATE TRIGGER poison AFTER INSERT ON frame WHEN new.id = 4 BEGIN INSERT INTO trap (chunkID) VALUES (-1); END;
            """
        )
        try await record(4, in: library, minutes: 4, window: 1, text: "uncommitted")
        await #expect(throws: (any Error).self) { try await library.commit() }
        #expect(try database.query("SELECT COUNT(*) FROM frame") { $0.integer(0) } == [2])
        try await record(3, in: library, minutes: 3, window: 1, text: "egret")
        try await library.commit()
        // A persistent fault should not be retried on every recording write.
        #expect(try await count("passage", of: library, at: location) == 4)
        #expect(try await found("lapwing", in: library) == [2])
        await library.recoverReplacedText(atLaunch: false)
        #expect(try await count("passage", of: library, at: location) == 3)
        #expect(try await library.pendingEntryRemoval() != nil)
        #expect(try await found("lapwing", in: library) == [2])
        #expect(try await found("egret", in: library) == [3])
        #expect(try await found("plover", in: library).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func replacingTextOutsideAPeriodKeepsItsSharedReadingAndPicture() async throws {
        let (library, _) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Birds")
        try await record(1, in: library, minutes: 1, window: 1, text: "tern")
        try await record(2, in: library, minutes: 2, window: 1, text: "tern")
        try await record(3, in: library, minutes: 3, window: 1, text: "egret")
        let ranges = VectorRanges.exact(dimension: 2)
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: ranges)
        let picture = FramePicture(hash: Data([1]), vector: ranges.coded([1, 0]), box: CGRect(x: 0, y: 0, width: 1, height: 1))
        try await library.setPictures([picture], forFrame: 1)
        try await library.commit()
        let periods = [DateInterval(start: date(0), end: date(1.5))]
        let query = SearchQuery(text: "tern")
        let before = try #require(try await library.scope(of: query, periods: periods, withPictures: true))
        #expect(before.pictures?.count == 1)
        #expect(before.entries.count == 2)
        try await library.setNoText(forFrame: 2)
        try await library.setNoText(forFrame: 3)
        try await library.commit()
        let after = try #require(try await library.scope(of: query, periods: periods, withPictures: true))
        #expect(after.entries.identifiers == before.entries.identifiers)
        #expect(after.readings.identifiers == before.readings.identifiers)
        #expect(after.pictures?.identifiers == before.pictures?.identifiers)
        #expect(try await found("tern", in: library) == [1])
        #expect(try await found("egret", in: library).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedCleanupSurvivesRestartUntilRecoverySucceeds() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Birds")
        try await record(1, in: library, minutes: 1, window: 1, text: "plover")
        try await record(2, in: library, minutes: 2, window: 1, text: "lapwing")
        try await record(3, in: library, minutes: 3, window: 1, text: "lapwing")
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        // Force an entire transaction rollback. Neither cleanup nor writing a
        // recovery note may put the already recorded frames at risk.
        try database.execute(
            """
            CREATE TRIGGER refuse BEFORE DELETE ON passage BEGIN SELECT RAISE(ROLLBACK, 'refused'); END;
            CREATE TRIGGER unwritable BEFORE INSERT ON property WHEN NEW.name = 'orphanedRowsLeft'
                BEGIN SELECT RAISE(ABORT, 'unwritable'); END;
            """
        )
        try await library.setNoText(forFrame: 1)
        try await library.setNoText(forFrame: 2)
        try await record(4, in: library, minutes: 4, window: 1, text: "egret")
        try await library.close()

        // The first launch encounters the same fault. The next one must still retry.
        let device: @Sendable () -> DeviceIdentity = { DeviceIdentity(identifier: "TEST", model: "Test1,1") }
        let blocked = try await Library.open(at: { location }, device: device)
        await blocked.recoverReplacedText(atLaunch: true)
        #expect(try await count("frame", of: blocked, at: location) == 4)
        #expect(try await count("passage", of: blocked, at: location) == 4)
        try await blocked.close()
        try database.execute("DROP TRIGGER refuse")

        let recovered = try await Library.open(at: { location }, device: device)
        await recovered.recoverReplacedText(atLaunch: true)
        #expect(try await count("passage", of: recovered, at: location) == 3)
        #expect(try await count("entry", of: recovered, at: location) == 3)
        #expect(try await count("reading", of: recovered, at: location) == 3)
        #expect(try await recovered.pendingEntryRemoval() != nil)
        #expect(try await found("plover", in: recovered).isEmpty)
        #expect(try await found("lapwing", in: recovered) == [3])
        #expect(try await found("egret", in: recovered) == [4])
        #expect(try database.query("PRAGMA foreign_key_check") { $0.text(0) }.isEmpty)
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
        try await recovered.close()
    }

    @Test(.timeLimit(.minutes(1))) func backgroundRecoveryFindsLateOrphansWithoutCommittingOpenCaptures() async throws {
        let (library, location) = try await makeLibrary(frameCount: 522, commitInterval: nil)
        try await open(1, in: library, minutes: 0, title: "Birds")
        for id: Int64 in 1...520 {
            try await record(id, in: library, minutes: Double(id), window: 1, text: "tern \(id)")
        }
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        // Simulate interruption after the replacement committed but before cleanup.
        try database.execute("UPDATE frame SET readingID = NULL WHERE id = 520")
        try await record(521, in: library, minutes: 521, window: 1, text: "egret")
        await library.recoverReplacedText(atLaunch: true)
        #expect(try database.query("SELECT COUNT(*) FROM frame") { $0.integer(0) } == [520])
        try await library.commit()
        #expect(try await count("reading", of: library, at: location) == 521)
        #expect(try await count("entry", of: library, at: location) == 521)
        #expect(try await found("egret", in: library) == [521])
        #expect(try database.query("PRAGMA foreign_key_check") { $0.text(0) }.isEmpty)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func recoveryRetriesAfterTheOpenCaptureRollsBack(readerBatch: Bool) async throws {
        let (library, location) = try await makeLibrary(commitInterval: nil)
        try await open(1, in: library, minutes: 0, title: "Birds")
        try await record(1, in: library, minutes: 1, window: 1, text: "tern")
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute(
            """
            UPDATE frame SET readingID = NULL WHERE id = 1;
            CREATE TABLE trap (chunkID INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER poison AFTER INSERT ON frame BEGIN INSERT INTO trap (chunkID) VALUES (-1); END;
            """
        )
        try await record(2, in: library, minutes: 2, window: 1, text: "egret")
        await library.recoverReplacedText(atLaunch: true)
        await #expect(throws: (any Error).self) { try await library.commit() }
        try database.execute("DROP TRIGGER poison")
        let countEntries = "SELECT COUNT(*) FROM entry WHERE passageID IS NOT NULL"
        #expect(try database.query(countEntries) { $0.integer(0) } == [1])

        // Nothing else is recorded. Both a batch and the timer can finish the work.
        if readerBatch {
            try await library.deleteReplacedText()
        } else {
            await library.recoverReplacedText(atLaunch: false)
        }
        #expect(try database.query(countEntries) { $0.integer(0) } == [0])
        #expect(try database.query("SELECT COUNT(*) FROM frame") { $0.integer(0) } == [1])
        #expect(try database.query("PRAGMA foreign_key_check") { $0.text(0) }.isEmpty)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func textReplacementLeavesAnInterruptedDeletionToRecovery() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, app: "com.example.Editor", title: "Journal")
        try await record(1, in: library, minutes: 1, window: 1, text: "Voyage")
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        for value in [#"{"bundleID":"com.example.Calendar"}"#, #"{"bundleID":null}"#, #"{"bundleID":""}"#, "{}"] {
            try await library.insert(EventRecord(
                kind: "event", deviceID: device, date: date(1), identifier: nil, value: value, source: "Tests"
            ))
        }
        #expect(try await library.applicationIdentifiers() == ["com.example.Calendar", "com.example.Editor"])
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        // Simulate records deleted just before shutdown, with their cleanup still pending.
        try database.execute(
            """
            INSERT INTO application(bundleID, icon, red, green, blue) VALUES
                ('com.example.editor', X'01', 0, 0, 0),
                ('com.example.calendar', X'02', 0, 0, 0),
                ('com.example.removed', X'03', 0, 0, 0);
            INSERT INTO storeApplication(bundleID, storefront, askedDate, expiryDate)
                SELECT bundleID, 'us', 1, 2 FROM application;
            INSERT INTO artwork(name, data) VALUES ('unused', X'01');
            INSERT OR REPLACE INTO property(name, value) VALUES ('orphanedRowsLeft', '1');
            """
        )
        try await library.setNoText(forFrame: 1)
        try await library.commit()
        #expect(try await library.applicationAppearances().count == 3)
        #expect(try await library.storeApplications().count == 3)
        #expect(try database.query("SELECT name FROM artwork") { $0.text(0) } == ["unused"])
        #expect(try await found("voyage", in: library).isEmpty)

        // The next deletion's runner takes them away.
        _ = await library.purge(before: .distantPast)
        let kept = ["com.example.calendar", "com.example.editor"]
        #expect(try await library.applicationAppearances().keys.sorted() == kept)
        #expect(try await library.storeApplications().keys.sorted() == kept)
        #expect(try database.query("SELECT name FROM artwork") { $0.text(0) }.isEmpty)
        #expect(try database.query("SELECT name FROM property WHERE name = 'orphanedRowsLeft'") { $0.text(0) }.isEmpty)
        #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
    }

    /// A word of the title and a word of a paragraph together find the frame that shows the
    /// paragraph, which is not the last frame of the window.
    @Test(.timeLimit(.minutes(1))) func aWordOfTheTitleAndAWordOfAParagraphFindTheFrameThatShowsTheParagraph() async throws {
        let (library, _) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Voyage Journal")
        try await record(1, in: library, minutes: 1, window: 1, text: "We left the harbour at dawn")
        try await record(2, in: library, minutes: 2, window: 1, text: "The albatross followed the ship for days")
        try await record(3, in: library, minutes: 3, window: 1, text: "Stores were counted on Sunday")
        try await open(2, in: library, minutes: 10, title: "Bird Atlas")
        try await record(4, in: library, minutes: 11, window: 2, text: "An albatross has the widest wings")

        #expect(try await found("journal albatross", in: library) == [2])
        #expect(try await found("atlas albatross", in: library) == [4])
        // The frame shows every word of the query between its text and its window's title,
        // so the line of the paragraph's word is marked.
        let results = try await library.search(SearchQuery(text: "journal albatross"))
        #expect(results.first?.passageID != nil)
        // The title by itself still finds the window, at its last frame.
        #expect(try await found("voyage", in: library).first == 3)
    }

    /// The same passage read under two titles is two entries, and a word of one title finds
    /// the frame of that title.
    @Test(.timeLimit(.minutes(1))) func thePassageUnderTwoTitlesIsFoundUnderTheTitleThatHoldsTheWord() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Draft")
        try await open(2, in: library, minutes: 10, title: "Final")
        try await open(3, in: library, minutes: 20, title: "Draft")
        let text = "Tides turn twice a day"
        try await record(1, in: library, minutes: 1, window: 1, text: text)
        try await record(2, in: library, minutes: 11, window: 2, text: text)
        try await record(3, in: library, minutes: 21, window: 3, text: text)

        // One passage; an entry under each title and one for each title by itself. The
        // passage under "Draft" on another visit is the same entry.
        #expect(try await count("passage WHERE id IN (SELECT passageID FROM entry)", of: library, at: location) == 1)
        #expect(try await count("entry WHERE passageID IS NOT NULL", of: library, at: location) == 2)
        #expect(try await count("entry WHERE passageID IS NULL", of: library, at: location) == 2)
        #expect(try await found("final tides", in: library) == [2])
        // Under "Draft" it was last there in frame 3.
        #expect(try await found("draft tides", in: library) == [3])
    }

    /// A window with no text on record is found by its title, and one that was never in
    /// front by the frame on screen at its end.
    @Test(.timeLimit(.minutes(1))) func aDescriptionIsAnEntryByItself() async throws {
        let (library, _) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, until: 5, title: "Ledger")
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        let results = try await library.search(SearchQuery(text: "ledger"))
        #expect(results.map(\.frame?.id) == [1])
        #expect(results.first?.passageID == nil)
    }

    /// Text behind the window in front, and text of a window with no description, stand in
    /// no document: their entries hold only the passage's words.
    @Test(.timeLimit(.minutes(1))) func textBehindTheWindowInFrontStandsInNoDocument() async throws {
        let (library, _) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, title: "Compass")
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        try await library.setReading(TextReading(source: .recognition, passages: [
            .init(part: .frontWindow, text: "needle points north"), .init(part: .elsewhere, text: "weather widget"),
        ]), forFrame: 1)

        let texts = try await library.entryTexts(after: 0, upTo: .max, limit: 10)
        #expect(texts.map(\.words) == ["editor\nCompass", "editor\nCompass\nneedle points north", "weather widget"])
        #expect(texts.map(\.title) == ["Compass", "Compass", nil])
        // The description by itself has nothing but its title for the model to read.
        #expect(texts.map(\.content) == ["Compass", "needle points north", "weather widget"])
        // Both words are in the frame, but in no one entry: the frame is found by either.
        #expect(try await found("compass widget", in: library) == [1])
    }

    @Test func anEntryIsReadByTheModelUnderItsTitle() {
        #expect(EmbeddingModel.passagePrefix(title: "Voyage Journal") == "title: Voyage Journal | text: ")
        #expect(EmbeddingModel.passagePrefix(title: nil) == "title: none | text: ")
        #expect(EmbeddingModel.passagePrefix(title: "") == "title: none | text: ")
        let page = EntryText(id: 1, title: "Tides", address: "https://example.com/tides", document: nil, passage: nil)
        #expect(page.words == "Tides\nhttps://example.com/tides")
        #expect(page.content == "https://example.com/tides")
        let passage = EntryText(id: 2, title: "Tides", address: "https://example.com/tides", document: "/tides.txt", passage: "twice a day")
        #expect(passage.words == "Tides\nhttps://example.com/tides\n/tides.txt\ntwice a day")
        #expect(passage.content == "twice a day")
        let shown = EntryText(id: 3, title: "Tides", address: nil, document: nil, passage: "twice a day", applications: ["Safari", "Notes"])
        #expect(shown.words == "Safari\nNotes\nTides\ntwice a day")
        #expect(shown.content == "twice a day")
    }

    /// A moment is found by the name of the app it was in beside what it showed, under the
    /// name each app had: the app's name is a word of every entry of its windows' documents,
    /// and not of text in no document.
    @Test(.timeLimit(.minutes(1))) func aMomentIsFoundByItsAppsNameBesideWhatItShowed() async throws {
        let (library, _) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, until: 5, app: "Numbers", title: "Household")
        try await record(1, in: library, minutes: 1, window: 1, text: "rent and groceries")
        try await open(2, in: library, minutes: 10, until: 15, app: "Pages", title: "Letter")
        try await record(2, in: library, minutes: 11, window: 2, text: "rent is due")
        // The same document in a second app: each name is a word of its entries.
        try await open(3, in: library, minutes: 20, until: 25, app: "Keynote", title: "Household")
        try await library.insert(FrameRecord(id: 3, date: date(21), chunkID: 1, chunkIndex: 3, windowSpanID: 3))

        #expect(try await found("numbers rent", in: library) == [1])
        #expect(try await found("pages rent", in: library) == [2])
        #expect(Set(try await found("keynote household", in: library)).contains(3))
        let texts = try await library.entryTexts(after: 0, upTo: .max, limit: 10)
        #expect(texts.first { $0.title == "Household" && $0.passage == nil }?.applications == ["Keynote", "Numbers"])
    }

    /// One page seen in two browsers: the text read the same in both is one entry, and it
    /// holds the second browser's name once that browser shows the page, though the entry
    /// was in the index of words before.
    @Test(.timeLimit(.minutes(1))) func aPageSeenInTwoBrowsersIsFoundByEithersName() async throws {
        let (library, _) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Tide Tables", url: "https://example.com/tides",
            displayID: 1, startDate: date(0), endDate: date(5)
        ))
        try await record(1, in: library, minutes: 1, window: 1, text: "high water at noon")
        // Another moment holds both words, so a search for both never falls back to either alone.
        try await open(3, in: library, minutes: 6, until: 8, app: "Notes", title: "Chores")
        try await record(3, in: library, minutes: 7, window: 3, text: "chrome polish at noon")
        #expect(try await found("safari noon", in: library) == [1])
        #expect(try await found("chrome noon", in: library) == [3])

        try await library.insert(frontWindow(
            id: 4, bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Tide Tables", url: "https://example.com/tides",
            displayID: 1, startDate: date(10), endDate: date(15)
        ))
        try await record(2, in: library, minutes: 11, window: 4, text: "high water at noon")
        // The page's entry was in the index before Chrome showed it, and now holds Chrome's name too.
        #expect(try await found("chrome noon", in: library).sorted() == [2, 3])
        #expect(try await found("safari noon", in: library) == [2])
    }

    /// The entries that hold every word come before any that hold some, and those that hold
    /// some are given only when none holds every word.
    @Test(.timeLimit(.minutes(1))) func entriesThatHoldEveryWordAreRankedAndOthersOnlyWhenThereAreNone() async throws {
        let (library, _) = try await makeLibrary()
        // A window for each, far enough apart that no result is taken for a look-alike of another.
        for (id, text) in [(Int64(1), "copper kettle on the stove"), (2, "copper wire"), (3, "kettle")] {
            try await open(id, in: library, minutes: Double(id) * 10, until: Double(id) * 10 + 5, title: nil)
            try await record(id, in: library, minutes: Double(id) * 10 + 1, window: id, text: text)
        }

        #expect(try await found("copper kettle", in: library) == [1])
        // The last word is still being typed.
        #expect(try await found("copper ket", in: library) == [1])
        // No entry holds both: those that hold either.
        #expect(Set(try await found("copper anchor", in: library)) == [1, 2])
        // Inside an app or a period, the entries that hold any word are given when none inside holds every word.
        let late = DateInterval(start: date(15), end: date(40))
        #expect(Set(try await library.search(SearchQuery(text: "copper kettle", period: late)).map(\.frame?.id)) == [2, 3])
    }

    /// Equal votes keep the order of arrival: the words' order before the meaning's, and
    /// inside an order by position.
    @Test func equalVotesKeepTheOrderOfArrival() {
        let merged = Library.order(of: [[5, 9], [7, 2]])
        #expect(merged.map(\.identifier) == [5, 7, 9, 2])
        #expect(merged[0].votes == merged[1].votes)
        // What both orders found comes before what one found, wherever it stood.
        #expect(Library.order(of: [[5, 9], [9, 2]]).map(\.identifier) == [9, 5, 2])
        #expect(Library.order(of: [[], [4, 3]]).map(\.identifier) == [4, 3])
    }

    /// Entries go with the recordings that showed them, and the index of words lets go of them.
    @Test(.timeLimit(.minutes(1))) func entriesGoWhenNothingShowsThemAnyMore() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SearchEntryTests-\(UUID().uuidString)"))
        let library = try Library(location: location)
        for chunk in [Int64(1), 2] {
            try await library.insert(ChunkRecord(
                id: chunk, relativePath: "\(chunk).mov", displayID: 1, width: 10, height: 10, startDate: date(Double(chunk - 1) * 100)
            ))
        }
        // The same title early and late; the paragraph under it only early, and late under no title.
        try await open(1, in: library, minutes: 0, until: 5, title: "Logbook")
        try await open(2, in: library, minutes: 100, until: 105, title: "Logbook")
        try await open(3, in: library, minutes: 110, until: 115, title: nil)
        let old = FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 0, windowSpanID: 1)
        try await library.insert(old)
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "fog all morning")]), forFrame: 1)
        for (id, window, text) in [(Int64(2), Int64(2), "clear skies"), (3, 3, "fog all morning")] {
            try await library.insert(FrameRecord(id: id, date: date(100 + Double(id)), chunkID: 2, chunkIndex: Int(id) - 2, windowSpanID: window))
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: id)
        }
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        // "Logbook", "fog" under it, "clear" under it, and "fog" under no title.
        #expect(try await count("entry", of: library, at: location) == 4)
        #expect(try await found("logbook fog", in: library) == [1])

        try await library.purge(before: date(50)).requireComplete()
        // The passage and the description are both still there, and nothing shows the one in the other.
        #expect(try await count("entry", of: library, at: location) == 3)
        #expect(try await count("passage", of: library, at: location) == 3)
        #expect(try await library.entryTexts(after: 0, upTo: .max, limit: 10).map(\.words) == ["editor\nLogbook", "editor\nLogbook\nclear skies", "fog all morning"])
        // No entry holds both words now; the two that hold one each are found.
        #expect(Set(try await found("logbook fog", in: library)) == [2, 3])
        #expect(try await found("fog", in: library) == [3])

        try await library.purge(before: date(200)).requireComplete()
        #expect(try await count("entry", of: library, at: location) == 0)
        #expect(try await count("reading", of: library, at: location) == 0)
        #expect(try await found("fog", in: library).isEmpty)
    }

    /// The text of a window is read in the document of the window of its app that was in
    /// front when it began.
    @Test(.timeLimit(.minutes(1))) func theTextOfAWindowStandsInTheDocumentOfItsWindow() async throws {
        let (library, location) = try await makeLibrary()
        try await open(1, in: library, minutes: 0, until: 10, app: "com.example.browser", title: "Lighthouses of Brittany")
        try await open(2, in: library, minutes: 10, until: 20, app: "com.example.notes", title: "Shopping")
        try await library.insert(FrameRecord(id: 1, date: date(5), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(15), chunkID: 1, chunkIndex: 2, windowSpanID: 2))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let text = TextReading(windowLines: ["The lamp turns every eight seconds"])
        for (app, minutes) in [("com.example.browser", 2.0), ("com.example.notes", 12)] {
            let value = WindowContentValue(bundleID: app, reading: nil, elementCount: 1, isTruncated: nil)
            _ = try await library.insert(SpanRecord(
                kind: WindowContentSource.kind, deviceID: device, startDate: date(minutes), endDate: date(minutes + 4), resolution: 5,
                identifier: nil, value: StateReading.encoded(value), source: "test"
            ), text: text)
        }
        // The same text held by two windows is one passage in two documents, and each span names its own reading.
        #expect(try await count("entry WHERE passageID IS NOT NULL", of: library, at: location) == 2)
        let spans = try await library.spans(from: date(0), to: date(20), kinds: [WindowContentSource.kind])
        let readings = spans.compactMap { try? JSONDecoder().decode(WindowContentValue.self, from: Data($0.value.utf8)).reading }
        #expect(Set(readings).count == 2)
        #expect(try await library.reading(id: readings[0]) == text)
        #expect(try await found("brittany lamp", in: library) == [1])
        #expect(try await found("shopping lamp", in: library) == [2])
    }

    /// A library of the schema before entries gets them when it is opened: each reading in
    /// the document it was read in, a copy for each further document, and the entries.
    @Test(.timeLimit(.minutes(1))) func aLibraryStoredBeforeEntriesGetsThem() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SearchEntryTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "pictureVectorFiles", device: .current)
            try database.execute("INSERT INTO device (identifier, model) VALUES ('OLD', 'Test1,1')")
            try database.run(
                "INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, frameCount, isSealed) VALUES (1, '1.mov', 1, 10, 10, ?, 4, 1)",
                date(0)
            )
            var passages: [String: Int64] = [:]
            func reading(_ id: Int64, _ source: TextReading.Source, _ uses: [(TextReading.Part, String)]) throws {
                try database.run("INSERT INTO reading (id, hash, source) VALUES (?, ?, ?)", id, Data([UInt8(id)] + [UInt8](repeating: 0, count: 15)), source.rawValue)
                for (position, use) in uses.enumerated() {
                    if passages[use.1] == nil {
                        passages[use.1] = Int64(passages.count + 1)
                        try database.run(
                            "INSERT INTO passage (id, hash, text) VALUES (?, ?, ?)", passages[use.1], TextReading.Passage(part: use.0, text: use.1).hash, use.1
                        )
                    }
                    try database.run(
                        "INSERT INTO readingPassage (readingID, position, passageID, part) VALUES (?, ?, ?, ?)", id, position, passages[use.1], use.0.rawValue
                    )
                }
            }
            func span(_ id: Int64, _ kind: String, from: Double, to: Double, _ value: String) throws {
                try database.run(
                    "INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, value, source, uuid) VALUES (?, ?, 1, ?, ?, 0, ?, 'test', ?)",
                    id, kind, date(from), date(to), value, UUID()
                )
            }
            func window(_ id: Int64, from: Double, to: Double, title: String?, reading: Int64?) throws {
                var value = WindowValue(bundleID: "editor", applicationName: "Editor", title: title, displayID: 1, isFront: true)
                value.reading = reading
                try span(id, SpanRecord.windowKind, from: from, to: to, StateReading.encoded(value))
            }
            try reading(1, .window, [(.title, "Alpha")])
            try reading(2, .window, [(.title, "Beta")])
            try reading(3, .recognition, [(.frontWindow, "shared paragraph"), (.elsewhere, "menu bar")])
            try reading(4, .recognition, [(.frontWindow, "only here")])
            try reading(5, .accessibility, [(.frontWindow, "hidden text")])
            try reading(6, .transcription, [(.speech, "hello there")])
            try window(1, from: 0, to: 10, title: "Alpha", reading: 1)
            try window(2, from: 10, to: 20, title: "Beta", reading: 2)
            try window(3, from: 20, to: 30, title: nil, reading: nil)
            // Reading 3 was shown under both titles and under none; reading 4 under one.
            for (id, readingID, windowID) in [(Int64(1), Int64(3), Int64(1)), (2, 3, 2), (3, 3, 3), (4, 4, 1)] {
                try database.run(
                    "INSERT INTO frame (id, date, chunkID, chunkIndex, readingID, windowSpanID, textState) VALUES (?, ?, 1, ?, ?, ?, 1)",
                    id, date(Double(windowID - 1) * 10 + Double(id)), id - 1, readingID, windowID
                )
            }
            try span(4, WindowContentSource.kind, from: 12, to: 18, #"{"bundleID":"editor","elementCount":1,"reading":5}"#)
            try span(5, SpanRecord.speechKind, from: 13, to: 14, #"{"provenance":"test","reading":6,"sound":1}"#)
        }

        let library = try Library(location: location)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("PRAGMA user_version") { Int($0.integer(0)) } == [Library.schemaVersion])
        #expect(try database.query("PRAGMA foreign_key_check") { _ in true }.isEmpty)
        let texts = try await library.entryTexts(after: 0, upTo: .max, limit: 100).map(\.words)
        #expect(texts.count == 9)
        #expect(Set(texts) == [
            "Editor\nAlpha", "Editor\nBeta", "shared paragraph", "menu bar", "Editor\nAlpha\nshared paragraph", "Editor\nBeta\nshared paragraph",
            "Editor\nAlpha\nonly here", "Editor\nBeta\nhidden text", "hello there",
        ])
        // The frames of each document name the reading in that document, with the same text.
        let shown = try database.query(
            "SELECT frame.id, frame.readingID, reading.descriptionID FROM frame JOIN reading ON reading.id = frame.readingID ORDER BY frame.id"
        ) { (frame: $0.integer(0), reading: $0.integer(1), description: $0.optionalInteger(2)) }
        #expect(shown.map(\.description) == [1, 2, nil, 1])
        #expect(shown[2].reading == 3 && shown[3].reading == 4)
        #expect(Set(shown.map(\.reading)).count == 4)
        for row in shown.prefix(3) {
            #expect(try await library.reading(id: row.reading)?.passages.map(\.text) == ["shared paragraph", "menu bar"])
        }
        // Every passage of a reading that is not a description names its entry.
        #expect(try database.query(
            "SELECT COUNT(*) FROM readingPassage JOIN reading ON reading.id = readingID WHERE (entryID IS NULL) != (source = 'window')"
        ) { $0.integer(0) } == [0])
        #expect(try await found("beta shared", in: library) == [2])
        #expect(try await found("alpha shared", in: library) == [1])
        #expect(try await found("alpha only", in: library) == [4])
        #expect(try await found("beta hidden", in: library) == [2])
        // The same text shown again under a title joins the reading that the migration made.
        try await library.insert(FrameRecord(id: 5, date: date(19), chunkID: 1, chunkIndex: 3, windowSpanID: 2))
        let again = try await library.setReading(
            TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "shared paragraph"), .init(part: .elsewhere, text: "menu bar")]),
            forFrame: 5
        )
        #expect(again == shown[1].reading)
        #expect(try await library.entryCount(after: 0) == 9)
    }
}
