import CryptoKit
import Foundation
import OSLog

/// The on-disk record of everything captured: chunks of video, the frames inside them,
/// their searchable text, and the activity log.
///
/// The capture pipeline is the only writer. It allocates identifiers itself (seeded from
/// `identifierSeeds()`), so rows can be written in order without waiting for the database.
actor Library {
    nonisolated let location: LibraryLocation
    private let database: SQLiteDatabase
    private let logger = Logger(subsystem: "Library", category: "Library")

    /// - Parameter device: The Mac the library is on, for rows a migration writes.
    init(location: LibraryLocation, device: DeviceIdentity = .current) throws {
        self.location = location
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;")
        try Self.migrate(database, device: device)
    }

    // MARK: Schema

    private static let migrations: [String] = [
        """
        CREATE TABLE chunk (
            id INTEGER PRIMARY KEY,
            relativePath TEXT NOT NULL,
            displayID INTEGER NOT NULL,
            width INTEGER NOT NULL,
            height INTEGER NOT NULL,
            startDate REAL NOT NULL,
            frameCount INTEGER NOT NULL DEFAULT 0,
            byteCount INTEGER NOT NULL DEFAULT 0,
            isSealed INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE segment (
            id INTEGER PRIMARY KEY,
            bundleID TEXT NOT NULL,
            appName TEXT NOT NULL,
            windowTitle TEXT,
            url TEXT,
            displayID INTEGER NOT NULL,
            startDate REAL NOT NULL,
            endDate REAL NOT NULL
        );
        CREATE INDEX segment_startDate ON segment(startDate);
        CREATE TABLE content (
            id INTEGER PRIMARY KEY,
            text TEXT NOT NULL,
            boxes BLOB NOT NULL
        );
        CREATE TABLE frame (
            id INTEGER PRIMARY KEY,
            date REAL NOT NULL,
            chunkID INTEGER NOT NULL REFERENCES chunk(id),
            chunkIndex INTEGER NOT NULL,
            segmentID INTEGER NOT NULL REFERENCES segment(id),
            contentID INTEGER REFERENCES content(id),
            isStarred INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX frame_date ON frame(date);
        CREATE INDEX frame_chunkID ON frame(chunkID);
        CREATE INDEX frame_segmentID ON frame(segmentID);
        CREATE INDEX frame_contentID ON frame(contentID);
        CREATE INDEX frame_isStarred ON frame(date) WHERE isStarred = 1;
        CREATE VIRTUAL TABLE contentSearch USING fts5(
            text, content = 'content', content_rowid = 'id', tokenize = 'porter unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER content_afterInsert AFTER INSERT ON content BEGIN
            INSERT INTO contentSearch(rowid, text) VALUES (new.id, new.text);
        END;
        CREATE TRIGGER content_afterDelete AFTER DELETE ON content BEGIN
            INSERT INTO contentSearch(contentSearch, rowid, text) VALUES ('delete', old.id, old.text);
        END;
        """,
        // Text of the frontmost window, other text and the window title are indexed apart
        // so search can weigh them.
        """
        ALTER TABLE content ADD COLUMN otherText TEXT NOT NULL DEFAULT '';
        ALTER TABLE content ADD COLUMN title TEXT NOT NULL DEFAULT '';
        UPDATE content SET title = COALESCE((
            SELECT segment.windowTitle FROM frame JOIN segment ON segment.id = frame.segmentID
            WHERE frame.contentID = content.id ORDER BY frame.id LIMIT 1
        ), '');
        DROP TRIGGER content_afterInsert;
        DROP TRIGGER content_afterDelete;
        DROP TABLE contentSearch;
        CREATE VIRTUAL TABLE contentSearch USING fts5(
            text, otherText, title, content = 'content', content_rowid = 'id',
            tokenize = 'porter unicode61 remove_diacritics 2'
        );
        INSERT INTO contentSearch(contentSearch, rank) VALUES ('rank', 'bm25(1.0, 0.3, 3.0)');
        CREATE TRIGGER content_afterInsert AFTER INSERT ON content BEGIN
            INSERT INTO contentSearch(rowid, text, otherText, title) VALUES (new.id, new.text, new.otherText, new.title);
        END;
        CREATE TRIGGER content_afterDelete AFTER DELETE ON content BEGIN
            INSERT INTO contentSearch(contentSearch, rowid, text, otherText, title)
            VALUES ('delete', old.id, old.text, old.otherText, old.title);
        END;
        INSERT INTO contentSearch(contentSearch) VALUES ('rebuild');
        """,
        // A star marks a moment in time, not a frame; the frame is looked up from the time.
        """
        CREATE TABLE star (date REAL PRIMARY KEY) WITHOUT ROWID;
        INSERT OR IGNORE INTO star SELECT date FROM frame WHERE isStarred = 1;
        DROP INDEX frame_isStarred;
        ALTER TABLE frame DROP COLUMN isStarred;
        """,
        // How each recorded app looked when it was last seen installed, for showing its
        // recordings after the app itself is gone.
        """
        CREATE TABLE application (
            bundleID TEXT PRIMARY KEY,
            icon BLOB NOT NULL,
            red REAL NOT NULL,
            green REAL NOT NULL,
            blue REAL NOT NULL
        );
        """,
        // Vectors that stand for the meaning of a screen's text, a few per distinct content,
        // and which model made them. They go when their content goes.
        """
        CREATE TABLE embedding (
            id INTEGER PRIMARY KEY,
            contentID INTEGER NOT NULL REFERENCES content(id) ON DELETE CASCADE,
            vector BLOB NOT NULL
        );
        CREATE INDEX embedding_contentID ON embedding(contentID);
        CREATE TABLE property (name TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
        """,
        // The activity log: states that held over a stretch of time (spans) and things that
        // happened at one moment (events), each with the device it was recorded on. A value
        // is stored as it was at the time, beside the system's identifier where there is one.
        """
        CREATE TABLE device (
            id INTEGER PRIMARY KEY,
            identifier TEXT NOT NULL UNIQUE,
            model TEXT NOT NULL
        );
        CREATE TABLE span (
            id INTEGER PRIMARY KEY,
            kind TEXT NOT NULL,
            deviceID INTEGER NOT NULL REFERENCES device(id),
            startDate REAL NOT NULL,
            endDate REAL,
            resolution REAL NOT NULL,
            identifier TEXT,
            value TEXT NOT NULL,
            source TEXT NOT NULL
        );
        CREATE INDEX span_startDate ON span(startDate);
        CREATE INDEX span_open ON span(id) WHERE endDate IS NULL;
        CREATE TABLE event (
            id INTEGER PRIMARY KEY,
            kind TEXT NOT NULL,
            deviceID INTEGER NOT NULL REFERENCES device(id),
            date REAL NOT NULL,
            identifier TEXT,
            value TEXT NOT NULL,
            source TEXT NOT NULL
        );
        CREATE INDEX event_date ON event(date);
        """,
        // Which window was in front is a window span like any other window's, not a table
        // of its own. Each segment becomes the span of its window, and frames point to it.
        // `temp.thisDevice` is filled in by `migrate`.
        """
        INSERT OR IGNORE INTO device (identifier, model) SELECT identifier, model FROM temp.thisDevice;
        CREATE TEMP TABLE spanOffset AS SELECT COALESCE(MAX(id), 0) AS value FROM span;
        INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, identifier, value, source)
        SELECT segment.id + (SELECT value FROM spanOffset), 'window',
            (SELECT device.id FROM device JOIN temp.thisDevice USING (identifier)),
            startDate, endDate, 0, NULL,
            json_patch('{}', json_object(
                'applicationName', appName, 'bundleID', bundleID, 'displayID', displayID,
                'isFront', json('true'), 'title', windowTitle, 'url', url
            )),
            'CapturePipeline'
        FROM segment;
        CREATE TABLE frameNew (
            id INTEGER PRIMARY KEY,
            date REAL NOT NULL,
            chunkID INTEGER NOT NULL REFERENCES chunk(id),
            chunkIndex INTEGER NOT NULL,
            contentID INTEGER REFERENCES content(id),
            windowSpanID INTEGER REFERENCES span(id)
        );
        INSERT INTO frameNew (id, date, chunkID, chunkIndex, contentID, windowSpanID)
        SELECT id, date, chunkID, chunkIndex, contentID, segmentID + (SELECT value FROM spanOffset) FROM frame;
        DROP TABLE frame;
        ALTER TABLE frameNew RENAME TO frame;
        CREATE INDEX frame_date ON frame(date);
        CREATE INDEX frame_chunkID ON frame(chunkID);
        CREATE INDEX frame_contentID ON frame(contentID);
        CREATE INDEX frame_windowSpanID ON frame(windowSpanID);
        DROP TABLE segment;
        DROP TABLE spanOffset;
        CREATE INDEX span_frontWindow ON span(startDate) WHERE kind = 'window' AND json_extract(value, '$.isFront');
        CREATE INDEX span_windowBundleID ON span(json_extract(value, '$.bundleID')) WHERE kind = 'window';
        """,
        // Text has one store whatever it came from; each row says where it came from.
        """
        ALTER TABLE content ADD COLUMN source TEXT NOT NULL DEFAULT 'recognition';
        """,
        // Whether a frame's text was read, so that "no text" does not also mean "not read yet".
        """
        ALTER TABLE frame ADD COLUMN textState INTEGER NOT NULL DEFAULT 0;
        UPDATE frame SET textState = 1 WHERE contentID IS NOT NULL;
        CREATE INDEX frame_notRead ON frame(id) WHERE textState = 0;
        """,
        // Pixels per point of the display, so a frame can be shown at the size it had.
        // Empty for chunks recorded before this was stored.
        """
        ALTER TABLE chunk ADD COLUMN scale REAL;
        """,
        // Text kept once however often it appears, named by the records that show it.
        """
        CREATE TABLE block (
            id INTEGER PRIMARY KEY,
            hash BLOB NOT NULL UNIQUE,
            text TEXT NOT NULL
        );
        """,
    ]

    private static func migrate(_ database: SQLiteDatabase, device: DeviceIdentity) throws {
        try database.execute("CREATE TEMP TABLE thisDevice (identifier TEXT NOT NULL, model TEXT NOT NULL)")
        try database.run("INSERT INTO thisDevice (identifier, model) VALUES (?, ?)", device.identifier, device.model)
        defer { try? database.execute("DROP TABLE temp.thisDevice") }
        let version = try database.query("PRAGMA user_version") { Int($0.integer(0)) }.first ?? 0
        for (index, migration) in migrations.enumerated().dropFirst(version) {
            try database.transaction {
                try database.execute(migration)
                try database.execute("PRAGMA user_version = \(index + 1)")
            }
        }
    }

    // MARK: Writing

    func identifierSeeds() throws -> IdentifierSeeds {
        func maximum(_ table: String) throws -> Int64 {
            try database.query("SELECT COALESCE(MAX(id), 0) FROM \(table)") { $0.integer(0) }.first ?? 0
        }
        return try IdentifierSeeds(
            chunk: maximum("chunk"), frame: maximum("frame"), content: maximum("content")
        )
    }

    func insert(_ chunk: ChunkRecord) throws {
        try database.run(
            "INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, scale) VALUES (?, ?, ?, ?, ?, ?, ?)",
            chunk.id, chunk.relativePath, Int64(chunk.displayID), chunk.width, chunk.height, chunk.startDate, chunk.scale
        )
    }

    /// Marks a chunk as finished and readable. Frame rows beyond what the file actually
    /// holds are dropped, so every remaining frame row is guaranteed to have an image.
    func sealChunk(id: Int64, frameCount: Int, byteCount: Int64) throws {
        try database.transaction {
            try database.run("DELETE FROM frame WHERE chunkID = ? AND chunkIndex >= ?", id, frameCount)
            if frameCount == 0 {
                try database.run("DELETE FROM chunk WHERE id = ?", id)
            } else {
                try database.run(
                    "UPDATE chunk SET frameCount = ?, byteCount = ?, isSealed = 1 WHERE id = ?", frameCount, byteCount, id
                )
            }
        }
    }

    func unsealedChunks() throws -> [(id: Int64, relativePath: String)] {
        try database.query("SELECT id, relativePath FROM chunk WHERE isSealed = 0") { ($0.integer(0), $0.text(1)) }
    }

    func insert(_ frame: FrameRecord) throws {
        try database.run(
            "INSERT INTO frame (id, date, chunkID, chunkIndex, windowSpanID) VALUES (?, ?, ?, ?, ?)",
            frame.id, frame.date, frame.chunkID, frame.chunkIndex, frame.windowSpanID
        )
    }

    /// Attaches recognized text to a frame. Pass `new` only the first time an identifier
    /// is used: the text, and the title of the window that was in front.
    func setContent(
        id contentID: Int64, inserting new: (content: FrameContent, title: String?)? = nil, forFrame frameID: Int64
    ) throws {
        try database.transaction {
            if let new {
                try database.run(
                    "INSERT INTO content (id, text, otherText, title, boxes) VALUES (?, ?, ?, ?, ?)",
                    contentID, new.content.frontText, new.content.otherText, new.title ?? "", new.content.packedBoxes
                )
            }
            try database.run(
                "UPDATE frame SET contentID = ?, textState = ? WHERE id = ?", contentID, FrameTextState.read.rawValue, frameID
            )
        }
    }

    /// Notes that a frame was read and had no text, or that reading it was given up.
    func setTextState(_ state: FrameTextState, forFrame frameID: Int64) throws {
        try database.run("UPDATE frame SET textState = ? WHERE id = ?", state.rawValue, frameID)
    }

    /// The newest viewable frames whose text nobody has read.
    func framesAwaitingText(limit: Int) throws -> [FrameAwaitingText] {
        try database.query(
            """
            SELECT \(Self.frameColumns), chunk.displayID, window.value FROM frame \(Self.frameJoins)
            WHERE frame.textState = 0 ORDER BY frame.id DESC LIMIT ?
            """,
            [limit]
        ) { row in
            let window = row.isNull(Self.frameColumnCount + 1) ? nil
                : try? JSONDecoder().decode(WindowValue.self, from: Data(row.text(Self.frameColumnCount + 1).utf8))
            let frame = window?.frame.flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
            return FrameAwaitingText(frame: Self.frameReference(row), displayID: UInt32(row.integer(Self.frameColumnCount)), windowFrame: frame)
        }
    }

    /// How many frames have been read for text, out of how many there are.
    func textProgress() throws -> (read: Int, total: Int) {
        try database.query("SELECT (SELECT COUNT(*) FROM frame WHERE textState != 0), (SELECT COUNT(*) FROM frame)") {
            (Int($0.integer(0)), Int($0.integer(1)))
        }.first ?? (0, 0)
    }

    // MARK: Stars

    /// Stars a moment. A star belongs to its time; what it shows is the frame found there.
    func addStar(at date: Date) throws {
        try database.run("INSERT OR IGNORE INTO star (date) VALUES (?)", date)
    }

    func removeStars(from start: Date, to end: Date) throws {
        try database.run("DELETE FROM star WHERE date >= ? AND date <= ?", start, end)
    }

    /// The starred moments within a range, in order.
    func starDates(from start: Date, to end: Date) throws -> [Date] {
        try database.query("SELECT date FROM star WHERE date >= ? AND date <= ? ORDER BY date", [start, end]) { $0.date(0) }
    }

    // MARK: Reading

    /// How many columns `frameColumns` has. Columns a query adds come after them.
    private static let frameColumnCount: Int32 = 9
    private static let frameColumns = """
        frame.id, frame.date, chunk.relativePath, frame.chunkIndex,
        COALESCE(json_extract(window.value, '$.bundleID'), ''), COALESCE(json_extract(window.value, '$.applicationName'), ''),
        json_extract(window.value, '$.title'), json_extract(window.value, '$.url'), chunk.scale
        """
    /// The display that was active at a moment: the one holding the window that was in
    /// front then, or last before then. `NULL` when no window is on record up to then.
    private static func activeDisplay(at date: String) -> String {
        """
        (SELECT json_extract(value, '$.displayID') FROM span
         WHERE \(isFrontWindow) AND startDate <= \(date) ORDER BY startDate DESC LIMIT 1)
        """
    }
    private static let isFrontWindow = "kind = 'window' AND json_extract(value, '$.isFront')"

    /// What `search` reads for each candidate: the frame, its text, the date it stands for
    /// and the content it shows.
    private typealias Candidate = (frame: FrameReference, content: FrameContent?, date: Date, contentID: Int64?)

    private static func candidate(_ row: SQLiteRow) -> Candidate {
        let first = frameColumnCount
        let content = row.isNull(first)
            ? nil : FrameContent(frontText: row.text(first), otherText: row.text(first + 1), packedBoxes: row.data(first + 2))
        return (frameReference(row), content, row.date(first + 3), row.optionalInteger(first + 4))
    }

    private static let frameJoins = """
        JOIN chunk ON chunk.id = frame.chunkID AND chunk.isSealed = 1
        LEFT JOIN span AS window ON window.id = frame.windowSpanID
        """

    private static func frameReference(_ row: SQLiteRow) -> FrameReference {
        FrameReference(
            id: row.integer(0), date: row.date(1), chunkRelativePath: row.text(2), chunkIndex: Int(row.integer(3)),
            bundleID: row.text(4), appName: row.text(5), windowTitle: row.optionalText(6), url: row.optionalText(7),
            scale: row.isNull(8) ? nil : row.double(8)
        )
    }

    /// The stretches during which a window was in front, within a range, in order.
    func frontWindows(from start: Date, to end: Date) throws -> [FrontWindowRecord] {
        try database.query(
            """
            SELECT id, json_extract(value, '$.bundleID'), json_extract(value, '$.applicationName'),
                json_extract(value, '$.title'), json_extract(value, '$.url'), json_extract(value, '$.displayID'),
                startDate, endDate, source
            FROM span WHERE \(Self.isFrontWindow) AND startDate <= ? AND (endDate IS NULL OR endDate >= ?)
            ORDER BY startDate, id
            """,
            [end, start]
        ) { row in
            FrontWindowRecord(
                id: row.integer(0), bundleID: row.text(1), appName: row.text(2), windowTitle: row.optionalText(3),
                url: row.optionalText(4), displayID: UInt32(row.integer(5)), startDate: row.date(6),
                endDate: row.isNull(7) ? nil : row.date(7), source: row.text(8)
            )
        }
    }

    /// The frame showing what the active display looked like at `date`: the latest frame
    /// of that display at or before the moment, or its earliest one after it.
    ///
    /// Which display was active is asked of the moment itself, not of the frame. A display
    /// gives a frame only when its picture changes, so its latest frame can be from long
    /// before the user's attention came to it, and is still what it showed.
    func frame(at date: Date) throws -> FrameReference? {
        func frame(_ comparison: String, order: String, onActiveDisplay: Bool) throws -> FrameReference? {
            try database.query(
                """
                SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
                WHERE frame.date \(comparison) ?1
                \(onActiveDisplay ? "AND chunk.displayID = \(Self.activeDisplay(at: "?1"))" : "")
                ORDER BY frame.date \(order) LIMIT 1
                """,
                [date], map: Self.frameReference
            ).first
        }
        // A display that has no frames at all (its identifier changed, or nothing is on
        // record about windows) leaves the frames of the others.
        return try frame("<=", order: "DESC", onActiveDisplay: true) ?? frame(">", order: "ASC", onActiveDisplay: true)
            ?? frame("<=", order: "DESC", onActiveDisplay: false) ?? frame(">", order: "ASC", onActiveDisplay: false)
    }

    /// The frames of the same display nearest to a frame in time, for standing in for it:
    /// on each side the frame next to it, then the nearest one kept in another chunk, in
    /// case the whole chunk cannot be read.
    func neighbors(of frame: FrameReference) throws -> (before: [FrameReference], after: [FrameReference]) {
        func nearest(_ comparison: String, order: String, inAnotherChunk: Bool) throws -> FrameReference? {
            try database.query(
                """
                SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
                WHERE frame.date \(comparison) ?1 AND frame.id != ?2
                    AND chunk.displayID = (SELECT displayID FROM chunk WHERE relativePath = ?3)
                    \(inAnotherChunk ? "AND chunk.relativePath != ?3" : "")
                ORDER BY frame.date \(order) LIMIT 1
                """,
                [frame.date, frame.id, frame.chunkRelativePath], map: Self.frameReference
            ).first
        }
        func candidates(_ comparison: String, order: String) throws -> [FrameReference] {
            var found: [FrameReference] = []
            for inAnotherChunk in [false, true] {
                if let candidate = try nearest(comparison, order: order, inAnotherChunk: inAnotherChunk),
                   !found.contains(candidate) { found.append(candidate) }
            }
            return found
        }
        return (try candidates("<=", order: "DESC"), try candidates(">=", order: "ASC"))
    }

    func frame(id: Int64) throws -> FrameReference? {
        try database.query(
            "SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins) WHERE frame.id = ?", [id], map: Self.frameReference
        ).first
    }

    /// The starts of the local-time hours within a range that contain at least one frame.
    func activeHours(from start: Date, to end: Date, timeZone: TimeZone = .current) throws -> [Date] {
        // Frames are bucketed by local hour: shifting by the zone's offset first keeps
        // zones that are not a whole number of hours from UTC on their own hour boundaries.
        let offset = Double(timeZone.secondsFromGMT(for: start))
        return try database.query(
            "SELECT DISTINCT CAST((date + ?) / 3600 AS INTEGER) FROM frame WHERE date >= ? AND date < ? ORDER BY 1",
            [offset, start, end]
        ) { Date(timeIntervalSince1970: $0.double(0) * 3600 - offset) }
    }

    /// The date of the first frame at or after `date`, for jumping to a point in time that
    /// may fall in a pause.
    func firstFrameDate(onOrAfter date: Date) throws -> Date? {
        try database.query("SELECT MIN(date) FROM frame WHERE date >= ?", [date]) {
            $0.isNull(0) ? nil : $0.date(0)
        }.first ?? nil
    }

    func content(forFrame frameID: Int64) throws -> FrameContent? {
        try database.query(
            """
            SELECT content.text, content.otherText, content.boxes
            FROM frame JOIN content ON content.id = frame.contentID WHERE frame.id = ?
            """,
            [frameID]
        ) { FrameContent(frontText: $0.text(0), otherText: $0.text(1), packedBoxes: $0.data(2)) }.first
    }

    /// Apps that have been recorded, most recently used first.
    func applications() throws -> [(bundleID: String, name: String)] {
        try database.query(
            """
            SELECT json_extract(value, '$.bundleID') AS bundleID, json_extract(value, '$.applicationName'), MAX(startDate)
            FROM span WHERE \(Self.isFrontWindow) GROUP BY bundleID ORDER BY MAX(startDate) DESC
            """
        ) { ($0.text(0), $0.text(1)) }
    }

    /// The saved looks of recorded apps, by bundle identifier.
    func applicationAppearances() throws -> [String: ApplicationAppearance] {
        let rows = try database.query("SELECT bundleID, icon, red, green, blue FROM application") {
            ($0.text(0), ApplicationAppearance(icon: $0.data(1), red: $0.double(2), green: $0.double(3), blue: $0.double(4)))
        }
        return Dictionary(rows) { _, last in last }
    }

    /// Saves how an app looks, replacing what was saved before. Nothing is written when
    /// the app looks as it did, or when it has no recordings to show it for.
    func save(_ appearance: ApplicationAppearance, forApplication bundleID: String) throws {
        try database.run(
            """
            INSERT INTO application (bundleID, icon, red, green, blue)
            SELECT ?, ?, ?, ?, ?
            WHERE EXISTS (SELECT 1 FROM span WHERE kind = 'window' AND json_extract(value, '$.bundleID') = ?)
            ON CONFLICT (bundleID) DO UPDATE SET icon = excluded.icon, red = excluded.red, green = excluded.green, blue = excluded.blue
            WHERE icon IS NOT excluded.icon OR red IS NOT excluded.red OR green IS NOT excluded.green OR blue IS NOT excluded.blue
            """,
            bundleID, appearance.icon, appearance.red, appearance.green, appearance.blue, bundleID
        )
    }

    /// - Parameter related: Contents whose text is close in meaning to the query, best
    ///   first, as found by the semantic index. They are merged with the word matches;
    ///   leave it empty to search by words alone.
    func search(_ query: SearchQuery, related: [RelatedContent] = [], limit: Int = 300) throws -> [SearchResult] {
        var conditions: [String] = []
        var bindings: [(any SQLiteBindable)?] = []
        let terms = query.terms
        if !terms.isEmpty {
            // Every word must match; the last one matches as a prefix so results appear while typing.
            let expression = terms.enumerated().map { index, term in
                "\"\(term)\"" + (index == terms.count - 1 ? "*" : "")
            }.joined(separator: " ")
            conditions.append("contentSearch MATCH ?")
            bindings.append(expression)
        }
        var applicationCondition: String?
        var applicationBindings: [(any SQLiteBindable)?] = []
        if !query.bundleIDs.isEmpty {
            applicationCondition = "json_extract(window.value, '$.bundleID') IN (\(query.bundleIDs.map { _ in "?" }.joined(separator: ", ")))"
            applicationBindings = query.bundleIDs.sorted()
            conditions.append(applicationCondition!)
            bindings.append(contentsOf: applicationBindings)
        }
        guard !query.isEmpty else { return [] }
        bindings.append(limit)

        // Text search yields one result per distinct screen content (its latest frame), best
        // match first: text in the frontmost window counts fully, text elsewhere 0.3 and the
        // window title 3 times (the weights are the index's rank setting). App-only
        // search yields the latest frame of each stretch a window was in front, newest first. Starred search
        // goes through the stars instead: each star with the frame shown at its time.
        let source: String
        var order = "frame.date DESC"
        var date = "frame.date"
        if query.isStarredOnly {
            source = """
                FROM star JOIN frame ON frame.id = (
                    SELECT shown.id FROM frame AS shown
                    JOIN chunk AS shownChunk ON shownChunk.id = shown.chunkID
                    WHERE shown.date <= star.date
                        AND shownChunk.displayID = COALESCE(\(Self.activeDisplay(at: "star.date")), shownChunk.displayID)
                    ORDER BY shown.date DESC LIMIT 1
                )
                """ + (terms.isEmpty ? "" : " JOIN contentSearch ON contentSearch.rowid = frame.contentID")
            order = terms.isEmpty ? "star.date DESC" : "contentSearch.rank, star.date DESC"
            date = "star.date"
        } else if !terms.isEmpty {
            source = """
                FROM contentSearch
                JOIN frame ON frame.id = (SELECT MAX(id) FROM frame WHERE contentID = contentSearch.rowid)
                """
            order = "contentSearch.rank, frame.id DESC"
        } else {
            source = "FROM span AS latest JOIN frame ON frame.id = (SELECT MAX(id) FROM frame WHERE windowSpanID = latest.id)"
            conditions.append("latest.kind = 'window'")
        }
        var rows = try database.query(
            """
            SELECT \(Self.frameColumns), content.text, content.otherText, content.boxes, \(date), frame.contentID
            \(source) \(Self.frameJoins) LEFT JOIN content ON content.id = frame.contentID
            \(conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")) ORDER BY \(order) LIMIT ?
            """,
            bindings, map: Self.candidate
        )
        // Lines are marked as matches only in results that hold every word of the query.
        // Results that came in by meaning, or by some of the words, would be marked at
        // whichever common word they happen to share with it.
        let exactFrameIDs = Set(rows.map(\.frame.id))
        if !related.isEmpty, !terms.isEmpty, !query.isStarredOnly {
            // With the semantic index at work the query is likely a description rather than
            // words to find, and few screens hold all of a description's words. So screens
            // holding some of them also get a say, after those holding all.
            var wordMatches = rows
            if terms.count > 1 {
                let anyWord = terms.map { "\"\($0)\"" }.joined(separator: " OR ")
                let partial = try database.query(
                    """
                    SELECT \(Self.frameColumns), content.text, content.otherText, content.boxes, frame.date, frame.contentID
                    \(source) \(Self.frameJoins) LEFT JOIN content ON content.id = frame.contentID
                    WHERE contentSearch MATCH ? \(applicationCondition.map { "AND " + $0 } ?? "") ORDER BY \(order) LIMIT ?
                    """,
                    [anyWord] + applicationBindings + [Self.partialMatchLimit], map: Self.candidate
                )
                wordMatches += partial.filter { !exactFrameIDs.contains($0.frame.id) }
            }
            rows = try merging(wordMatches, with: related, applicationCondition: applicationCondition, applicationBindings)
        }
        // The same thing often stays on screen across many frames. A text result that looks
        // like one of the last few accepted is dropped. Starred moments are all kept, each
        // chosen on purpose, except that stars showing the same frame make one result.
        var results: [SearchResult] = []
        for (frame, content, date, _) in rows where !results.contains(where: { $0.frame.id == frame.id }) {
            let matchingLines = (query.isStarredOnly || exactFrameIDs.contains(frame.id) ? content?.lines : nil)?.filter { line in
                let text = line.text.lowercased()
                return terms.contains { text.contains($0) }
            } ?? []
            let result = SearchResult(frame: frame, date: date, matches: matchingLines.map(\.box))
            let isLookAlike = !terms.isEmpty && !query.isStarredOnly
                && results.suffix(Self.lookAlikeLookback).contains { $0.isLookAlike(of: result) }
            if !isLookAlike { results.append(result) }
        }
        return results
    }

    /// Merges word matches with contents that are close in meaning into one order. Each
    /// list votes by position alone (reciprocal rank fusion), because a word-match rank and
    /// a similarity are not on one scale; what both lists found rises above what one did.
    private func merging(
        _ wordMatches: [Candidate], with related: [RelatedContent],
        applicationCondition: String?, _ applicationBindings: [(any SQLiteBindable)?]
    ) throws -> [Candidate] {
        var candidates: [Int64: Candidate] = [:]
        var scores: [Int64: Double] = [:]
        func vote(_ contentID: Int64, position: Int) {
            scores[contentID, default: 0] += 1 / Double(Self.fusionOffset + position + 1)
        }
        for (position, row) in wordMatches.enumerated() {
            guard let contentID = row.contentID else { continue }
            candidates[contentID] = row
            vote(contentID, position: position)
        }
        let missing = related.map(\.contentID).filter { candidates[$0] == nil }
        if !missing.isEmpty {
            // The identifiers travel as one JSON array, so the statement is the same
            // whatever their number.
            let identifiers = "[" + missing.map(String.init).joined(separator: ",") + "]"
            let fetched = try database.query(
                """
                SELECT \(Self.frameColumns), content.text, content.otherText, content.boxes, frame.date, frame.contentID
                FROM content
                JOIN frame ON frame.id = (SELECT MAX(id) FROM frame WHERE contentID = content.id)
                \(Self.frameJoins)
                WHERE content.id IN (SELECT value FROM json_each(?))
                \(applicationCondition.map { "AND " + $0 } ?? "")
                """,
                [identifiers] + applicationBindings, map: Self.candidate
            )
            for row in fetched {
                if let contentID = row.contentID { candidates[contentID] = row }
            }
        }
        for (position, hit) in related.enumerated() where candidates[hit.contentID] != nil {
            vote(hit.contentID, position: position)
        }
        return candidates.sorted { first, second in
            let (firstScore, secondScore) = (scores[first.key] ?? 0, scores[second.key] ?? 0)
            return firstScore != secondScore ? firstScore > secondScore : first.value.frame.id > second.value.frame.id
        }.map(\.value)
    }

    /// The constant of reciprocal rank fusion: how quickly a list's vote falls with position.
    private static let fusionOffset = 60
    /// How many screens holding only some of the query's words take part in the merge.
    private static let partialMatchLimit = 100

    /// How many of the latest accepted search results a new one is compared with.
    private static let lookAlikeLookback = 20

    func statistics() throws -> LibraryStatistics {
        let earliest = try database.query("SELECT MIN(startDate) FROM chunk") { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
        // What the library takes on disk is everything in its folder: chunks still being
        // written, the database and its journal, and downloaded models.
        var byteCount: Int64 = 0
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        let files = FileManager.default.enumerator(at: location.directory, includingPropertiesForKeys: Array(keys))
        while let url = files?.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            byteCount += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return LibraryStatistics(byteCount: byteCount, earliestDate: earliest)
    }

    // MARK: Embeddings

    /// Makes the stored vectors belong to `model`: vectors another model made are deleted,
    /// since they cannot be compared with this model's.
    func prepareEmbeddings(forModel model: String) throws {
        let current = try database.query("SELECT value FROM property WHERE name = 'embeddingModel'") { $0.text(0) }.first
        guard current != model else { return }
        try database.transaction {
            try database.execute("DELETE FROM embedding")
            try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('embeddingModel', ?)", model)
        }
    }

    /// The newest contents that have no vectors yet, with what is needed to make them.
    func contentsAwaitingEmbedding(limit: Int) throws -> [EmbeddingSource] {
        try database.query(
            """
            SELECT content.id, content.title, content.text, content.otherText, COALESCE((
                SELECT json_extract(span.value, '$.applicationName') FROM frame JOIN span ON span.id = frame.windowSpanID
                WHERE frame.contentID = content.id LIMIT 1
            ), '')
            FROM content WHERE NOT EXISTS (SELECT 1 FROM embedding WHERE embedding.contentID = content.id)
            ORDER BY content.id DESC LIMIT ?
            """,
            [limit]
        ) {
            EmbeddingSource(
                contentID: $0.integer(0), title: $0.text(1), frontText: $0.text(2), otherText: $0.text(3), appName: $0.text(4)
            )
        }
    }

    func insertEmbeddings(_ vectors: [Data], forContent contentID: Int64) throws {
        try database.transaction {
            for vector in vectors {
                try database.run("INSERT INTO embedding (contentID, vector) VALUES (?, ?)", contentID, vector)
            }
        }
    }

    /// Stored vectors with a row identifier above `rowID`, in order, for loading the
    /// in-memory index and keeping it current.
    func embeddings(after rowID: Int64) throws -> [StoredEmbedding] {
        try database.query("SELECT id, contentID, vector FROM embedding WHERE id > ? ORDER BY id", [rowID]) {
            StoredEmbedding(rowID: $0.integer(0), contentID: $0.integer(1), vector: $0.data(2))
        }
    }

    /// How many contents have vectors, out of how many there are.
    func embeddingProgress() throws -> (embedded: Int, total: Int) {
        try database.query(
            "SELECT (SELECT COUNT(DISTINCT contentID) FROM embedding), (SELECT COUNT(*) FROM content)"
        ) { (Int($0.integer(0)), Int($0.integer(1))) }.first ?? (0, 0)
    }

    // MARK: Activity log

    /// The row of a device, made on first use. A device is known by the identifier of its
    /// hardware; its name is a value that changes and is recorded in spans.
    func deviceID(identifier: String, model: String) throws -> Int64 {
        try database.run("INSERT OR IGNORE INTO device (identifier, model) VALUES (?, ?)", identifier, model)
        return try database.query("SELECT id FROM device WHERE identifier = ?", [identifier]) { $0.integer(0) }.first ?? 0
    }

    /// Stores a span and returns its identifier. A span that still holds has no end date.
    @discardableResult
    func insert(_ span: SpanRecord) throws -> Int64 {
        try database.transaction {
            try database.run(
                """
                INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, identifier, value, source)
                VALUES (NULLIF(?, 0), ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                span.id, span.kind, span.deviceID, span.startDate, span.endDate, span.resolution, span.identifier, span.value, span.source
            )
            return try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
        }
    }

    /// Ends a span. Its resolution becomes the coarser of its start's and its end's.
    func endSpan(id: Int64, at date: Date, resolution: TimeInterval) throws {
        try database.run(
            "UPDATE span SET endDate = MAX(?, startDate), resolution = MAX(resolution, ?) WHERE id = ? AND endDate IS NULL",
            date, resolution, id
        )
    }

    /// Stores blocks of text, each once, and returns their rows in the order given.
    func blockIDs(for texts: [String]) throws -> [Int64] {
        try database.transaction {
            try texts.map { text in
                let hash = Data(SHA256.hash(data: Data(text.utf8)).prefix(16))
                try database.run("INSERT OR IGNORE INTO block (hash, text) VALUES (?, ?)", hash, text)
                return try database.query("SELECT id FROM block WHERE hash = ?", [hash]) { $0.integer(0) }.first ?? 0
            }
        }
    }

    /// The text of blocks, in the order asked for. A block that is gone gives nothing.
    func blockTexts(_ ids: [Int64]) throws -> [String] {
        try ids.compactMap { id in try database.query("SELECT text FROM block WHERE id = ?", [id]) { $0.text(0) }.first }
    }

    func insert(_ event: EventRecord) throws {
        try database.run(
            "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, ?, ?)",
            event.kind, event.deviceID, event.date, event.identifier, event.value, event.source
        )
    }

    /// Notes that the activity log was writing at `checkpoint`, for `resumeActivity` to
    /// find after a launch.
    func setActivityCheckpoint(_ checkpoint: ActivityCheckpoint) throws {
        try database.run(
            "INSERT OR REPLACE INTO property (name, value) VALUES ('activityCheckpoint', ?)",
            "\(checkpoint.date.timeIntervalSince1970) \(checkpoint.resolution)"
        )
    }

    func activityCheckpoint() throws -> ActivityCheckpoint? {
        let stored = try database.query("SELECT value FROM property WHERE name = 'activityCheckpoint'") { $0.text(0) }.first
        let parts = stored?.split(separator: " ").compactMap { Double($0) } ?? []
        guard parts.count == 2 else { return nil }
        return ActivityCheckpoint(date: Date(timeIntervalSince1970: parts[0]), resolution: parts[1])
    }

    /// Puts the log in order when the app starts writing it again at `date`. Spans left
    /// open by a run that ended without closing them are ended at the last checkpoint, and
    /// the stretch from that checkpoint to `date` is stored as one during which the log
    /// was not available, so that it does not read as a stretch where nothing happened.
    func resumeActivity(at date: Date, deviceID: Int64, source: String) throws {
        try database.transaction {
            guard let checkpoint = try activityCheckpoint() else {
                try database.run("UPDATE span SET endDate = startDate WHERE endDate IS NULL AND deviceID = ?", deviceID)
                return
            }
            try database.run(
                """
                UPDATE span SET endDate = MAX(?, startDate), resolution = MAX(resolution, ?)
                WHERE endDate IS NULL AND deviceID = ?
                """,
                checkpoint.date, checkpoint.resolution, deviceID
            )
            guard date > checkpoint.date else { return }
            try database.run(
                """
                INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source)
                VALUES (?, ?, ?, ?, ?, 'activity', '{"reason":"notRunning"}', ?)
                """,
                SpanRecord.unavailableKind, deviceID, checkpoint.date, date, checkpoint.resolution, source
            )
        }
    }

    /// The spans that held at any time within a range, in order of their start.
    /// - Parameter kinds: The kinds wanted; `nil` for all.
    func spans(from start: Date, to end: Date, kinds: Set<String>? = nil) throws -> [SpanRecord] {
        // The kinds travel as one JSON array, so the statement is the same whatever their number.
        let kindList = kinds.map { StateReading.encoded($0.sorted()) }
        return try database.query(
            """
            SELECT id, kind, deviceID, startDate, endDate, resolution, identifier, value, source FROM span
            WHERE startDate <= ? AND (endDate IS NULL OR endDate >= ?)
                AND (?3 IS NULL OR kind IN (SELECT value FROM json_each(?3)))
            ORDER BY startDate, id
            """,
            [end, start, kindList]
        ) { row in
            SpanRecord(
                id: row.integer(0), kind: row.text(1), deviceID: row.integer(2), startDate: row.date(3),
                endDate: row.isNull(4) ? nil : row.date(4), resolution: row.double(5), identifier: row.optionalText(6),
                value: row.text(7), source: row.text(8)
            )
        }
    }

    /// The events within a range, in order.
    func events(from start: Date, to end: Date) throws -> [EventRecord] {
        try database.query(
            """
            SELECT id, kind, deviceID, date, identifier, value, source FROM event
            WHERE date >= ? AND date <= ? ORDER BY date, id
            """,
            [start, end]
        ) { row in
            EventRecord(
                id: row.integer(0), kind: row.text(1), deviceID: row.integer(2), date: row.date(3),
                identifier: row.optionalText(4), value: row.text(5), source: row.text(6)
            )
        }
    }

    // MARK: Deleting

    /// Deletes every sealed chunk whose frames are all older than `cutoff`, with its rows.
    func purge(before cutoff: Date) throws {
        let chunks = try database.query(
            """
            SELECT id, relativePath FROM chunk
            WHERE isSealed = 1 AND startDate < ? AND NOT EXISTS (SELECT 1 FROM frame WHERE chunkID = chunk.id AND date >= ?)
            """,
            [cutoff, cutoff]
        ) { ($0.integer(0), $0.text(1)) }
        try database.transaction {
            for (id, _) in chunks {
                try database.run("DELETE FROM frame WHERE chunkID = ?", id)
                try database.run("DELETE FROM chunk WHERE id = ?", id)
            }
            // The activity log goes by the same cutoff: events, and spans that ended before
            // it. The span of a window stays while a remaining frame shows that window.
            try database.run(
                """
                DELETE FROM span WHERE endDate IS NOT NULL AND endDate < ?
                    AND id NOT IN (SELECT windowSpanID FROM frame WHERE windowSpanID IS NOT NULL)
                """,
                cutoff
            )
            try database.run("DELETE FROM event WHERE date < ?", cutoff)
            // A star goes with the recordings it marked: one from before the cutoff with
            // no frame left at or before it.
            try database.run(
                "DELETE FROM star WHERE date < ?1 AND date < COALESCE((SELECT MIN(date) FROM frame), ?1)", cutoff
            )
            try deleteOrphanedRows()
        }
        guard !chunks.isEmpty else { return }
        for (_, relativePath) in chunks {
            try? FileManager.default.removeItem(at: location.chunkURL(relativePath: relativePath))
        }
        logger.info("Purged \(chunks.count) chunks older than \(cutoff)")
    }

    /// Deletes text that no frame or span refers to any more, and the looks of apps of which no
    /// window is on record.
    private func deleteOrphanedRows() throws {
        try database.run("DELETE FROM content WHERE id NOT IN (SELECT contentID FROM frame WHERE contentID IS NOT NULL)")
        try database.run(
            """
            DELETE FROM block WHERE id NOT IN (
                SELECT named.value FROM span, json_each(span.value, '$.blocks') AS named WHERE span.kind = 'windowContent'
            )
            """
        )
        try database.run(
            """
            DELETE FROM application
            WHERE bundleID NOT IN (SELECT json_extract(value, '$.bundleID') FROM span WHERE kind = 'window')
            """
        )
    }

    /// Removes rows left without frames after interrupted chunks were trimmed at launch.
    func cleanUpAfterRecovery() throws {
        try database.transaction { try deleteOrphanedRows() }
    }

    /// Deletes all recordings. Capture and the activity log must be stopped first.
    func deleteAll() throws {
        try database.transaction {
            try database.execute("DELETE FROM property WHERE name = 'activityCheckpoint'")
            for table in ["frame", "content", "chunk", "application", "span", "event", "star", "block"] {
                try database.execute("DELETE FROM \(table)")
            }
        }
        try database.execute("VACUUM")
        try? FileManager.default.removeItem(at: location.chunksDirectory)
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
    }
}
