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
    private let wordIndex: WordIndex
    /// How many times passages were deleted since the library was opened, by which the
    /// word index tells that it holds passages that are gone.
    private var passageRemovalCount = 0
    private let logger = Logger(subsystem: "Library", category: "Library")
    /// How long after its first change a transaction of gathered changes is committed; `nil`
    /// to leave every commit to the caller of `commit()`.
    private let commitInterval: Duration?
    /// Whether a transaction of gathered changes is open.
    private var isGathering = false
    private var commitTask: Task<Void, Never>?
    /// Why the last gathered changes could not be committed, until a change reports it.
    private var commitFailure: (any Error)?
    /// The vectors of the pictures, once `preparePictures` said which files and code make them.
    private var pictureVectors: VectorStore?

    /// The longest that a change waits for its commit: what the app loses of the last
    /// seconds when it stops without notice. Chromium's history database commits at the
    /// same interval.
    static let standardCommitInterval: Duration = .seconds(10)
    /// The log of writes is moved into the database file once it holds this many pages:
    /// SQLite's own default.
    private static let checkpointPageCount = 1_000

    /// - Parameter device: The Mac the library is on, for rows a migration writes.
    /// - Parameter commitInterval: How long a change waits for its commit; `nil` to leave every
    ///   commit to the caller of `commit()`.
    init(location: LibraryLocation, device: DeviceIdentity = .current, commitInterval: Duration? = Library.standardCommitInterval) throws {
        self.location = location
        self.commitInterval = commitInterval
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        database = try SQLiteDatabase(url: location.databaseURL)
        // Before anything is written: a library from a newer build has tables and rows in
        // shapes this build does not know, and writing in its own shapes would damage it.
        let version = try database.query("PRAGMA user_version") { Int($0.integer(0)) }.first ?? 0
        guard version <= Self.schemaVersion else { throw MigrationError.newerVersion(found: version, known: Self.schemaVersion) }
        // Rows deleted leave their pages free in the file. In incremental mode the file keeps
        // what it needs to give them back (`giveBackFreePages`); a new file takes the mode here,
        // before its first table, and a file made without it takes it by one VACUUM below.
        try database.execute("PRAGMA auto_vacuum = INCREMENTAL")
        // The log of writes keeps the size it reached until it is cut: a VACUUM or a large
        // deletion would leave it as large as the pages it wrote. 512 KB is Android's default.
        // A change that is undone alone (`change`) needs the pages as they were before it.
        // SQLite keeps them in a temporary file unless told to keep them in memory, and in a
        // file they were a third of all the bytes the library wrote.
        try database.execute(
            """
            PRAGMA journal_mode = WAL; PRAGMA journal_size_limit = 524288; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;
            PRAGMA temp_store = MEMORY;
            """
        )
        try Self.migrate(database, at: location, from: version, device: device)
        if try database.query("PRAGMA auto_vacuum", map: { $0.integer(0) }) != [2] {
            try database.execute("VACUUM")
        }
        wordIndex = WordIndex(directory: location.wordIndexDirectory)
        // A migration may have deleted much.
        try Self.giveBackFreePages(of: database)
        // What the last run and the migrations left in the log of writes goes into the file.
        try database.checkpoint()
    }

    isolated deinit {
        commitTask?.cancel()
        // Closing the connection would undo the changes that wait.
        if isGathering { try? database.run("COMMIT") }
    }

    /// Cuts the pages that deleted rows left free off the end of the file, so that the disk
    /// gets back what the library no longer holds. Done after the work that deletes in bulk;
    /// the few pages that everyday writes free are used again by the next rows.
    private static func giveBackFreePages(of database: SQLiteDatabase) throws {
        try database.execute("PRAGMA incremental_vacuum")
    }

    /// Gives back the free pages after a change that deleted much, and moves what the change
    /// wrote out of the log of writes, which it may have filled many times over.
    private func giveBackFreePages() throws {
        try Self.giveBackFreePages(of: database)
        try database.checkpoint()
    }

    enum PictureStorageError: Error {
        /// `preparePictures` has not said which files and code make the pictures.
        case notPrepared
        /// A vector is not of the size of the stored ones.
        case vectorOfAnotherSize
    }

    enum MigrationError: LocalizedError {
        /// Rows were left referring to rows that are gone.
        case brokenReferences(version: Int)
        /// The library was migrated by a newer build, to a schema version this one does not have.
        case newerVersion(found: Int, known: Int)

        var errorDescription: String? {
            switch self {
            case .brokenReferences(let version): "Migrating the library to version \(version) left rows referring to rows that are gone."
            case .newerVersion(let found, let known): "The library is at schema version \(found); this build knows versions up to \(known)."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .brokenReferences: nil
            case .newerVersion: "The library is from a newer version of Computer History. Install the latest version of Computer History to open it."
            }
        }
    }

    /// The schema version this build makes: `PRAGMA user_version` counts the migrations applied.
    static var schemaVersion: Int { migrations.count }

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
        // One store for all text. A passage is a piece of text kept once, with a word index;
        // a reading is the text one source gave at one moment, as passages in order. The
        // text kept until now is moved over by `moveTextToReadings` before the next entry.
        """
        CREATE TABLE passage (
            id INTEGER PRIMARY KEY,
            hash BLOB NOT NULL UNIQUE,
            text TEXT NOT NULL
        );
        CREATE VIRTUAL TABLE passageSearch USING fts5(
            text, content = 'passage', content_rowid = 'id', tokenize = 'porter unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER passage_afterInsert AFTER INSERT ON passage BEGIN
            INSERT INTO passageSearch(rowid, text) VALUES (new.id, new.text);
        END;
        CREATE TRIGGER passage_afterDelete AFTER DELETE ON passage BEGIN
            INSERT INTO passageSearch(passageSearch, rowid, text) VALUES ('delete', old.id, old.text);
        END;
        CREATE TABLE reading (
            id INTEGER PRIMARY KEY,
            hash BLOB NOT NULL UNIQUE,
            source TEXT NOT NULL,
            layout BLOB
        );
        CREATE TABLE readingPassage (
            readingID INTEGER NOT NULL REFERENCES reading(id) ON DELETE CASCADE,
            position INTEGER NOT NULL,
            passageID INTEGER NOT NULL REFERENCES passage(id),
            part INTEGER NOT NULL,
            PRIMARY KEY (readingID, position)
        ) WITHOUT ROWID;
        CREATE INDEX readingPassage_passageID ON readingPassage(passageID);
        CREATE TABLE contentReading (contentID INTEGER PRIMARY KEY, readingID INTEGER NOT NULL);
        """,
        // Frames name their reading. The earlier stores of text go, and so do the vectors
        // made from them: a vector now belongs to a passage.
        """
        CREATE TABLE frameNew (
            id INTEGER PRIMARY KEY,
            date REAL NOT NULL,
            chunkID INTEGER NOT NULL REFERENCES chunk(id),
            chunkIndex INTEGER NOT NULL,
            readingID INTEGER REFERENCES reading(id),
            windowSpanID INTEGER REFERENCES span(id),
            textState INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO frameNew (id, date, chunkID, chunkIndex, readingID, windowSpanID, textState)
        SELECT id, date, chunkID, chunkIndex, (SELECT readingID FROM contentReading WHERE contentID = frame.contentID),
            windowSpanID, textState
        FROM frame;
        DROP TABLE frame;
        ALTER TABLE frameNew RENAME TO frame;
        CREATE INDEX frame_date ON frame(date);
        CREATE INDEX frame_chunkID ON frame(chunkID);
        CREATE INDEX frame_readingID ON frame(readingID);
        CREATE INDEX frame_windowSpanID ON frame(windowSpanID);
        CREATE INDEX frame_notRead ON frame(id) WHERE textState = 0;
        CREATE INDEX span_reading ON span(json_extract(value, '$.reading')) WHERE kind = 'windowContent';
        DROP TABLE contentReading;
        DROP TABLE embedding;
        DROP TRIGGER content_afterInsert;
        DROP TRIGGER content_afterDelete;
        DROP TABLE contentSearch;
        DROP TABLE content;
        DROP TABLE block;
        CREATE TABLE embedding (
            id INTEGER PRIMARY KEY,
            passageID INTEGER NOT NULL UNIQUE REFERENCES passage(id) ON DELETE CASCADE,
            vector BLOB NOT NULL
        );
        """,
        // A window span names a reading too: the window's description.
        """
        DROP INDEX span_reading;
        CREATE INDEX span_reading ON span(json_extract(value, '$.reading'));
        """,
        // The words of the passages are indexed outside the database (`WordIndex`), which
        // tells passages apart by identifier alone: an identifier is never given twice.
        """
        DROP TRIGGER passage_afterInsert;
        DROP TRIGGER passage_afterDelete;
        DROP TABLE passageSearch;
        CREATE TABLE passageNew (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            hash BLOB NOT NULL UNIQUE,
            text TEXT NOT NULL
        );
        INSERT INTO passageNew (id, hash, text) SELECT id, hash, text FROM passage;
        DROP TABLE passage;
        ALTER TABLE passageNew RENAME TO passage;
        """,
        // Pictures: each kept once with its vector, and where each frame shows it. An
        // identifier is never given twice, so vectors can be loaded from the last one seen.
        """
        CREATE TABLE picture (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            hash BLOB NOT NULL UNIQUE,
            vector BLOB NOT NULL
        );
        CREATE TABLE framePicture (
            frameID INTEGER NOT NULL REFERENCES frame(id) ON DELETE CASCADE,
            pictureID INTEGER NOT NULL REFERENCES picture(id) ON DELETE CASCADE,
            box BLOB NOT NULL,
            PRIMARY KEY (frameID, pictureID, box)
        ) WITHOUT ROWID;
        CREATE INDEX framePicture_picture ON framePicture(pictureID, frameID);
        ALTER TABLE frame ADD COLUMN pictureState INTEGER NOT NULL DEFAULT 0;
        CREATE INDEX frame_picturesNotLookedAt ON frame(id) WHERE pictureState = 0;
        """,
        // The vectors of passages are kept in files of their own (`VectorStore`), where a
        // search reads them without loading them, under their provenance. Nothing records
        // which files made the vectors here, so they go and are made again.
        """
        DROP TABLE embedding;
        DELETE FROM property WHERE name = 'embeddingModel';
        """,
        // Windows by app, then whether in front, then start: finding an app's windows, the
        // latest window of each app in front (`applications`) and every app recorded are
        // walks of this one index, not scans of every window.
        """
        DROP INDEX span_windowBundleID;
        CREATE INDEX span_windowApplication
            ON span(json_extract(value, '$.bundleID'), json_extract(value, '$.isFront'), startDate) WHERE kind = 'window';
        """,
        // Sound: one file for each stretch in which the Mac played or heard something, with
        // a track for each source. What was said is a span of the activity log that names
        // a reading, like any other text.
        """
        CREATE TABLE sound (
            id INTEGER PRIMARY KEY,
            relativePath TEXT NOT NULL,
            startDate REAL NOT NULL,
            endDate REAL,
            byteCount INTEGER NOT NULL DEFAULT 0,
            textState INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX sound_startDate ON sound(startDate);
        CREATE INDEX sound_notRead ON sound(id) WHERE textState = 0;
        CREATE INDEX span_sound ON span(json_extract(value, '$.sound')) WHERE kind = 'speech';
        """,
        // The web sites seen in windows, by host, with the icon each gives for itself.
        """
        CREATE TABLE site (
            host TEXT PRIMARY KEY,
            icon BLOB,
            checkedDate REAL NOT NULL
        ) WITHOUT ROWID;
        """,
        // A frame is given up on only once reading it from its chunk failed too. The frames
        // given up on before, many of them only because Vision was not ready yet, get that
        // reading.
        "UPDATE frame SET textState = 0 WHERE textState = 2;",
        // Frames whose reading did not finish wait with those nobody has tried, behind them.
        """
        DROP INDEX frame_notRead;
        CREATE INDEX frame_awaitingText ON frame(textState, id) WHERE textState IN (0, 3);
        """,
        // A key press names its key as the system's menus do: the arrows, delete keys, page
        // and line keys and F1 to F20 were stored as the characters AppKit gives them, which
        // no font draws, and a space as a space.
        """
        UPDATE event SET value = json_set(value, '$.keys', replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(json_extract(value, '$.keys'), char(63232), '↑'), char(63233), '↓'), char(63234), '←'), char(63235), '→'), char(63236), 'F1'), char(63237), 'F2'), char(63238), 'F3'), char(63239), 'F4'), char(63240), 'F5'), char(63241), 'F6'), char(63242), 'F7'), char(63243), 'F8'), char(63244), 'F9'), char(63245), 'F10'), char(63246), 'F11'), char(63247), 'F12'), char(63248), 'F13'), char(63249), 'F14'), char(63250), 'F15'), char(63251), 'F16'), char(63252), 'F17'), char(63253), 'F18'), char(63254), 'F19'), char(63255), 'F20'), char(63272), '⌦'), char(63273), '↖'), char(63275), '↘'), char(63276), '⇞'), char(63277), '⇟'), char(63289), '⌧'), char(127), '⌫'))
        WHERE kind = 'keyPress';
        UPDATE event SET value = json_set(value, '$.keys', substr(json_extract(value, '$.keys'), 1, length(json_extract(value, '$.keys')) - 1) || '␣')
        WHERE kind = 'keyPress' AND substr(json_extract(value, '$.keys'), -1) = ' ';
        """,
        // Pictures are kept under their provenance, the files and the code that made them.
        // Nothing records which code made the pictures here, so they are made again.
        "DELETE FROM property WHERE name = 'pictureModel';",
        // A span is named outside the app by a UUID of its own, which no change to the
        // library's rows changes (`LibraryLink`). `nameSpansByUUID` gives one to every span.
        """
        ALTER TABLE span ADD COLUMN uuid BLOB;
        CREATE UNIQUE INDEX span_uuid ON span(uuid);
        """,
        // Speech is kept under its provenance, the files and the code that wrote it down.
        // Nothing records which files wrote the speech here, so its value keeps the model's
        // identifier, and its sounds are transcribed again (`prepareSpeech`). A sound is
        // transcribed one window at a time, while it is still being recorded, and each window
        // of a track transcribed is a row: where a sound has been transcribed to.
        """
        UPDATE span SET value = json_remove(json_set(value, '$.provenance', json_extract(value, '$.model')), '$.model')
        WHERE kind = 'speech';
        CREATE TABLE soundWindow (
            soundID INTEGER NOT NULL REFERENCES sound(id) ON DELETE CASCADE,
            track TEXT NOT NULL,
            start INTEGER NOT NULL,
            end INTEGER NOT NULL,
            PRIMARY KEY (soundID, track, start)
        ) WITHOUT ROWID;
        """,
        // The text of the windows of some apps in a period, which a search kept to those
        // apps looks up, as it does their windows (`span_windowApplication`).
        """
        CREATE INDEX span_windowContentApplication
            ON span(json_extract(value, '$.bundleID'), startDate) WHERE kind = 'windowContent';
        """,
        // The vectors of pictures are kept as the vectors of passages are, in files of their
        // own (`VectorStore`), where a search reads them without loading them; a picture's
        // row keeps its hash, by which a frame that shows it again finds it. Each kind of
        // vector has its folder (`moveVectorsToFoldersByKind`).
        "",
    ]

    /// The schema versions whose entry makes a table again that other tables refer to.
    /// SQLite can only do that with foreign keys off; they are checked before the entry is kept.
    private static let tableRebuilds: Set<Int> = [15, 28]

    /// Work on the stored data that SQL alone cannot do, by the schema version it follows.
    private static let dataMoves: [Int: @Sendable (SQLiteDatabase, LibraryLocation) throws -> Void] = [
        12: { database, _ in try moveTextToReadings(database) }, 14: { database, _ in try moveTitlesToWindowDescriptions(database) },
        23: { database, _ in try nameModifiersByIdentifier(database) }, 25: { database, _ in try nameSpansByUUID(database) },
        28: moveVectorsToFoldersByKind,
    ]

    /// Moves the vectors of the pictures from their rows into a store of vectors, and the
    /// stores of the passages' vectors into the folder of their kind. The names of the
    /// files and the values of `state` are written out here, as they are at this version.
    ///
    /// The files are not part of the database's transaction, so each step leaves what a
    /// second run of the entry needs: a folder moved is not found again, and the pictures'
    /// folder is made anew from the rows, which go only when the entry is kept.
    private static func moveVectorsToFoldersByKind(_ database: SQLiteDatabase, location: LibraryLocation) throws {
        let files = FileManager.default
        let kinds = [location.passageVectorsDirectory, location.pictureVectorsDirectory]
        let folders = (try? files.contentsOfDirectory(at: location.vectorsDirectory, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where !kinds.map(\.lastPathComponent).contains(folder.lastPathComponent) {
            // The file of identifiers is named for what it holds in a store of any kind.
            let identifiers = folder.appending(path: "passages")
            if files.fileExists(atPath: identifiers.path) { try files.moveItem(at: identifiers, to: folder.appending(path: "identifiers")) }
            let state = folder.appending(path: "state")
            if let data = try? Data(contentsOf: state), var values = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                values["version"] = 2
                values["format"] = "signedBytes"
                try JSONSerialization.data(withJSONObject: values).write(to: state, options: .atomic)
            }
            try files.createDirectory(at: location.passageVectorsDirectory, withIntermediateDirectories: true)
            try files.moveItem(at: folder, to: location.passageVectorsDirectory.appending(path: folder.lastPathComponent))
        }

        try? files.removeItem(at: location.pictureVectorsDirectory)
        let provenance = try database.query("SELECT value FROM property WHERE name = 'pictureProvenance'") { $0.text(0) }.first
        let length = try database.query("SELECT length(vector) FROM picture LIMIT 1") { Int($0.integer(0)) }.first
        if let provenance, let length {
            let store = try VectorStore(
                directory: location.pictureVectorsDirectory.appending(path: provenance, directoryHint: .isDirectory), format: .halfFloats,
                dimension: length / 2
            )
            var last: Int64 = 0
            while true {
                let rows = try database.query("SELECT id, vector FROM picture WHERE id > ? ORDER BY id LIMIT 4096", [last]) {
                    (identifier: $0.integer(0), vector: $0.data(1))
                }
                guard let newest = rows.last else { break }
                try store.append(rows)
                last = newest.identifier
            }
            try store.synchronize()
        }
        // An identifier is still never given twice: the new table counts on from where the old one was.
        try database.execute(
            """
            CREATE TABLE pictureNew (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                hash BLOB NOT NULL UNIQUE
            );
            INSERT INTO pictureNew (id, hash) SELECT id, hash FROM picture;
            DELETE FROM sqlite_sequence WHERE name = 'pictureNew';
            INSERT INTO sqlite_sequence (name, seq) SELECT 'pictureNew', seq FROM sqlite_sequence WHERE name = 'picture';
            DROP TABLE picture;
            ALTER TABLE pictureNew RENAME TO picture;
            """
        )
    }

    /// Gives every span a UUID of its own. SQL alone cannot: a random value in one statement
    /// is not certain to differ from row to row, and a UUID has fixed version bits.
    private static func nameSpansByUUID(_ database: SQLiteDatabase) throws {
        for id in try database.query("SELECT id FROM span WHERE uuid IS NULL", map: { $0.integer(0) }) {
            try database.run("UPDATE span SET uuid = ? WHERE id = ?", UUID(), id)
        }
    }

    /// Gives key presses and clicks their modifier keys by identifier, as they are recorded
    /// now, from the symbols they were stored as. The names are written out here, as they
    /// were at this version.
    private static func nameModifiersByIdentifier(_ database: SQLiteDatabase) throws {
        let names: [(symbol: Character, name: String)] = [("⌃", "control"), ("⌥", "option"), ("⇧", "shift"), ("⌘", "command")]
        func identifiers(_ symbols: Substring) -> [String] { names.filter { symbols.contains($0.symbol) }.map(\.name) }
        let rows = try database.query("SELECT id, kind, value FROM event WHERE kind IN ('keyPress', 'click')") {
            ($0.integer(0), $0.text(1), $0.text(2))
        }
        for (id, kind, value) in rows {
            guard var object = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any] else { continue }
            if kind == "keyPress", let keys = object["keys"] as? String {
                let held = identifiers(keys.prefix { character in names.contains { $0.symbol == character } })
                if !held.isEmpty { object["modifiers"] = held }
            } else if kind == "click", let symbols = object["modifiers"] as? String {
                object["modifiers"] = identifiers(Substring(symbols))
            } else {
                continue
            }
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            try database.run("UPDATE event SET value = ? WHERE id = ?", String(decoding: data, as: UTF8.self), id)
        }
    }

    /// Moves recognized text and window text from the stores they had into readings.
    private static func moveTextToReadings(_ database: SQLiteDatabase) throws {
        let contents = try database.query("SELECT id, text, otherText, title, boxes FROM content") {
            ($0.integer(0), FrameContent(frontText: $0.text(1), otherText: $0.text(2), packedBoxes: $0.data(4)), $0.text(3))
        }
        for (id, content, title) in contents {
            // At this version a frame's reading began with the title of the window in front.
            var reading = content.reading
            if !title.isEmpty {
                reading = TextReading(
                    source: reading.source, passages: [TextReading.Passage(part: .title, text: title)] + reading.passages, layout: reading.layout
                )
            }
            let readingID = try store(reading, in: database)
            try database.run("INSERT INTO contentReading (contentID, readingID) VALUES (?, ?)", id, readingID)
        }
        let spans = try database.query("SELECT id FROM span WHERE kind = 'windowContent'") { $0.integer(0) }
        for id in spans {
            let blocks = try database.query(
                """
                SELECT block.text FROM span, json_each(span.value, '$.blocks') AS named JOIN block ON block.id = named.value
                WHERE span.id = ? ORDER BY named.key
                """,
                [id]
            ) { $0.text(0) }
            let lines = blocks.flatMap { $0.components(separatedBy: "\n") }
            let readingID = try store(TextReading(windowLines: lines), in: database)
            try database.run(
                "UPDATE span SET value = json_set(json_remove(value, '$.blocks'), '$.reading', ?) WHERE id = ?", readingID, id
            )
        }
    }

    /// Runs the entries of `migrations` after `version` up to `target`. A test of an entry
    /// makes a library at the version before it this way, so that the entry runs once, on the
    /// schema it was written for.
    static func migrate(
        _ database: SQLiteDatabase, at location: LibraryLocation, from version: Int, to target: Int = schemaVersion, device: DeviceIdentity
    ) throws {
        try database.execute("CREATE TEMP TABLE thisDevice (identifier TEXT NOT NULL, model TEXT NOT NULL)")
        try database.run("INSERT INTO thisDevice (identifier, model) VALUES (?, ?)", device.identifier, device.model)
        defer { try? database.execute("DROP TABLE temp.thisDevice") }
        for (index, migration) in migrations.enumerated().dropFirst(version).prefix(target - version) {
            let rebuildsTables = tableRebuilds.contains(index + 1)
            if rebuildsTables { try database.execute("PRAGMA foreign_keys = OFF") }
            defer { if rebuildsTables { try? database.execute("PRAGMA foreign_keys = ON") } }
            try database.transaction {
                try database.execute(migration)
                try dataMoves[index + 1]?(database, location)
                if rebuildsTables, try !database.query("PRAGMA foreign_key_check", map: { _ in true }).isEmpty {
                    throw MigrationError.brokenReferences(version: index + 1)
                }
                try database.execute("PRAGMA user_version = \(index + 1)")
            }
        }
    }

    /// How many pages the library has written to its log of writes since it was opened.
    func writtenPageCount() -> Int { database.writtenPageCount }

    // MARK: Committing

    /// When a change is committed.
    private enum Commit {
        /// With the changes that come within `commitInterval` of the first of them, in one
        /// transaction: what the recorder writes all the time.
        case gathered
        /// Before the call returns, with the changes gathered so far: a change that a file
        /// outside the database depends on, or that the user made by hand.
        case atOnce
    }

    /// Makes one change to the database: all of what `body` writes is kept, or none of it.
    ///
    /// Each commit writes every page it changed to the log of writes, whole, and the pages
    /// the recorder changes are few and the same from one change to the next: the ends of
    /// the tables and of their indexes. So the changes are gathered into one transaction
    /// that is committed `commitInterval` after its first change, which writes each of those
    /// pages once for all of them. The library reads through the same connection and sees
    /// every change at once, committed or not.
    private func change<T>(commit: Commit = .gathered, _ body: () throws -> T) throws -> T {
        // Changes that could not be committed are gone. The next change fails in their
        // place, so that whoever makes it reports what its own failure would have.
        if let failure = commitFailure {
            commitFailure = nil
            throw failure
        }
        if !isGathering {
            try database.run("BEGIN IMMEDIATE")
            isGathering = true
            if let commitInterval {
                commitTask = Task { [weak self] in
                    guard (try? await Task.sleep(for: commitInterval)) != nil else { return }
                    await self?.commitGathered()
                }
            }
        }
        try database.run("SAVEPOINT change")
        let result: T
        do {
            result = try body()
            try database.run("RELEASE change")
        } catch {
            try? database.run("ROLLBACK TO change")
            try? database.run("RELEASE change")
            throw error
        }
        if commit == .atOnce { try self.commit() }
        return result
    }

    /// Commits the changes gathered so far. After it, nothing the library was given is lost
    /// when the app stops without notice.
    func commit() throws {
        commitTask?.cancel()
        commitTask = nil
        guard isGathering else { return }
        isGathering = false
        do {
            try database.run("COMMIT")
        } catch {
            try? database.run("ROLLBACK")
            // The pictures of the changes that are gone have their vectors in the files still.
            try? reconcilePictureVectors()
            throw error
        }
        if database.logPageCount >= Self.checkpointPageCount { try database.checkpoint() }
    }

    /// Commits the changes gathered and brings the vectors of the pictures to the disk, before
    /// the app quits. While the app runs the vectors are written and not waited for: bringing
    /// them to the disk stops the library for tens of milliseconds, and vectors that a
    /// failure of power loses are found missing when the library is next opened
    /// (`reconcilePictureVectors`) and made again.
    func prepareToClose() throws {
        try commit()
        try pictureVectors?.synchronize()
    }

    private func commitGathered() {
        do {
            try commit()
        } catch {
            logger.error("Could not commit the changes gathered: \(String(describing: error))")
            commitFailure = error
        }
    }

    // MARK: Writing

    func identifierSeeds() throws -> IdentifierSeeds {
        func maximum(_ table: String) throws -> Int64 {
            try database.query("SELECT COALESCE(MAX(id), 0) FROM \(table)") { $0.integer(0) }.first ?? 0
        }
        return try IdentifierSeeds(chunk: maximum("chunk"), frame: maximum("frame"))
    }

    func insert(_ chunk: ChunkRecord) throws {
        // The chunk's file is made next. Its row is committed first, so that a file is never
        // without the row by which it is found again after the app stopped without notice.
        try change(commit: .atOnce) {
            try database.run(
                "INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, scale) VALUES (?, ?, ?, ?, ?, ?, ?)",
                chunk.id, chunk.relativePath, Int64(chunk.displayID), chunk.width, chunk.height, chunk.startDate, chunk.scale
            )
        }
    }

    /// Marks a chunk as finished and readable. Frame rows beyond what the file actually
    /// holds are dropped, so every remaining frame row is guaranteed to have an image.
    func sealChunk(id: Int64, frameCount: Int, byteCount: Int64) throws {
        try change(commit: .atOnce) {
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
        try change {
            try database.run(
                "INSERT INTO frame (id, date, chunkID, chunkIndex, windowSpanID) VALUES (?, ?, ?, ?, ?)",
                frame.id, frame.date, frame.chunkID, frame.chunkIndex, frame.windowSpanID
            )
        }
    }

    /// Gives every window span the reading of its description, and takes the window's title
    /// out of the readings of recognized text, where it was kept before.
    private static func moveTitlesToWindowDescriptions(_ database: SQLiteDatabase) throws {
        let spans = try database.query("SELECT id, value FROM span WHERE kind = ?", [SpanRecord.windowKind]) { ($0.integer(0), $0.text(1)) }
        for (id, value) in spans {
            let described = try describing(value, in: database)
            if described != value { try database.run("UPDATE span SET value = ? WHERE id = ?", described, id) }
        }
        let titled = try database.query(
            "SELECT DISTINCT readingID FROM readingPassage JOIN reading ON reading.id = readingID WHERE part = ? AND source = ?",
            [TextReading.Part.title.rawValue, TextReading.Source.recognition.rawValue]
        ) { $0.integer(0) }
        for id in titled {
            guard var reading = try reading(id: id, in: database) else { continue }
            reading = TextReading(source: reading.source, passages: reading.passages.filter { $0.part != .title }, layout: reading.layout)
            let untitled = try store(reading, in: database)
            try database.run("UPDATE frame SET readingID = ? WHERE readingID = ?", untitled, id)
            try database.run("DELETE FROM reading WHERE id = ?", id)
        }
        try database.run("DELETE FROM passage WHERE id NOT IN (SELECT passageID FROM readingPassage)")
    }

    /// The value of a window span with the reading of the window's description stored and
    /// named in it. A value that is not a window's is returned as it is.
    private static func describing(_ value: String, in database: SQLiteDatabase) throws -> String {
        guard var window = try? JSONDecoder().decode(WindowValue.self, from: Data(value.utf8)) else { return value }
        window.reading = try window.descriptionReading.map { try store($0, in: database) }
        return StateReading.encoded(window)
    }

    /// Stores a reading, it and each of its passages once, and returns its row.
    @discardableResult
    func store(_ reading: TextReading) throws -> Int64 {
        try change { try Self.store(reading, in: database) }
    }

    private static func store(_ reading: TextReading, in database: SQLiteDatabase) throws -> Int64 {
        var identity = SHA256()
        identity.update(data: Data(reading.source.rawValue.utf8))
        var passageIDs: [Int64] = []
        for passage in reading.passages {
            let hash = passage.hash
            try database.run("INSERT OR IGNORE INTO passage (hash, text) VALUES (?, ?)", hash, passage.text)
            passageIDs.append(try database.query("SELECT id FROM passage WHERE hash = ?", [hash]) { $0.integer(0) }.first ?? 0)
            identity.update(data: [UInt8(passage.part.rawValue)] + hash)
        }
        identity.update(data: reading.layout ?? Data())
        let hash = Data(identity.finalize().prefix(16))
        if let id = try database.query("SELECT id FROM reading WHERE hash = ?", [hash], map: { $0.integer(0) }).first { return id }
        try database.run("INSERT INTO reading (hash, source, layout) VALUES (?, ?, ?)", hash, reading.source.rawValue, reading.layout)
        let id = try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
        for (position, passage) in reading.passages.enumerated() {
            try database.run(
                "INSERT INTO readingPassage (readingID, position, passageID, part) VALUES (?, ?, ?, ?)",
                id, position, passageIDs[position], passage.part.rawValue
            )
        }
        return id
    }

    /// A stored reading, or `nil` when it is gone.
    func reading(id: Int64) throws -> TextReading? {
        try Self.reading(id: id, in: database)
    }

    private static func reading(id: Int64, in database: SQLiteDatabase) throws -> TextReading? {
        guard let (source, layout) = try database.query("SELECT source, layout FROM reading WHERE id = ?", [id], map: {
            (TextReading.Source(rawValue: $0.text(0)), $0.isNull(1) ? nil : $0.data(1))
        }).first, let source else { return nil }
        let passages = try database.query(
            """
            SELECT use.part, passage.text FROM readingPassage AS use JOIN passage ON passage.id = use.passageID
            WHERE use.readingID = ? ORDER BY use.position
            """,
            [id]
        ) { TextReading.Passage(part: TextReading.Part(rawValue: $0.integer(0)) ?? .elsewhere, text: $0.text(1)) }
        return TextReading(source: source, passages: passages, layout: layout)
    }

    /// Attaches the text recognized in a frame to it, and returns the reading's row.
    @discardableResult
    func setReading(_ reading: TextReading, forFrame frameID: Int64) throws -> Int64 {
        try change {
            let id = try Self.store(reading, in: database)
            try setReading(id: id, forFrame: frameID)
            return id
        }
    }

    /// Attaches a reading that is stored already to a frame that shows the same text.
    func setReading(id readingID: Int64, forFrame frameID: Int64) throws {
        try change {
            try database.run(
                "UPDATE frame SET readingID = ?, textState = ? WHERE id = ?", readingID, TextState.read.rawValue, frameID
            )
        }
    }

    /// Notes that a frame was read and had no text, or that reading it was given up.
    func setTextState(_ state: TextState, forFrame frameID: Int64) throws {
        try change { try database.run("UPDATE frame SET textState = ? WHERE id = ?", state.rawValue, frameID) }
    }

    /// Viewable frames whose text is still to be read, from one chunk, in the order the chunk
    /// holds them, so that the chunk is decoded once for all of them. The chunk is the one
    /// that holds the newest frame nobody has tried, or, when every frame has been tried, the
    /// newest frame whose reading did not finish; of that chunk come the frames in the same
    /// state as that frame. With `since`, only frames captured from then on count.
    func framesAwaitingText(limit: Int, since: Date? = nil) throws -> [FrameAwaitingText] {
        let bound = Self.frameBound(since)
        return try database.query(
            """
            WITH newest AS (
                SELECT frame.chunkID, frame.textState FROM frame JOIN chunk ON chunk.id = frame.chunkID AND chunk.isSealed = 1
                WHERE frame.textState IN (0, 3) \(bound.condition) ORDER BY frame.textState, frame.id DESC LIMIT 1
            )
            SELECT \(Self.frameColumns), chunk.displayID, window.value FROM frame \(Self.frameJoins)
            WHERE frame.chunkID = (SELECT chunkID FROM newest) AND frame.textState = (SELECT textState FROM newest) \(bound.condition)
            ORDER BY frame.chunkIndex LIMIT ?
            """,
            bound.values + bound.values + [limit as (any SQLiteBindable)?]
        ) { row in
            let window = row.isNull(Self.frameColumnCount + 1) ? nil
                : try? JSONDecoder().decode(WindowValue.self, from: Data(row.text(Self.frameColumnCount + 1).utf8))
            let frame = window?.frame.flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
            return FrameAwaitingText(frame: Self.frameReference(row), displayID: UInt32(row.integer(Self.frameColumnCount)), windowFrame: frame)
        }
    }

    /// The condition that a frame was captured at `since` or later, for a query's `WHERE`, and
    /// the values it takes; nothing without a time. Frames are numbered in the order they are
    /// captured, so the condition is on the number, which the indexes of the frames that wait
    /// are in the order of: the first frame of that time is found once, by the index of dates.
    private static func frameBound(_ since: Date?) -> (condition: String, values: [(any SQLiteBindable)?]) {
        guard let since else { return ("", []) }
        return ("AND frame.id >= (SELECT id FROM frame WHERE date >= ? ORDER BY date LIMIT 1)", [since])
    }

    /// How many frames captured since `date` wait for their text to be read, and how many
    /// for their pictures to be found, the frames of chunks not sealed yet among them.
    func framesAwaiting(since date: Date) throws -> (text: Int, pictures: Int) {
        let bound = Self.frameBound(date)
        return try database.query(
            """
            SELECT (SELECT COUNT(*) FROM frame WHERE frame.textState IN (0, 3) \(bound.condition)),
                (SELECT COUNT(*) FROM frame WHERE frame.pictureState = 0 \(bound.condition))
            """,
            bound.values + bound.values
        ) { (Int($0.integer(0)), Int($0.integer(1))) }.first ?? (0, 0)
    }

    /// How many frames need no more reading for text (read, or unreadable), out of how many there are.
    func textProgress() throws -> (read: Int, total: Int) {
        try database.query("SELECT (SELECT COUNT(*) FROM frame WHERE textState NOT IN (0, 3)), (SELECT COUNT(*) FROM frame)") {
            (Int($0.integer(0)), Int($0.integer(1)))
        }.first ?? (0, 0)
    }

    /// How many complete sounds there are, and how many of them were transcribed or found
    /// to hold nothing that could be.
    func speechProgress() throws -> (read: Int, total: Int) {
        try database.query(
            "SELECT (SELECT COUNT(*) FROM sound WHERE endDate IS NOT NULL AND textState != 0), (SELECT COUNT(*) FROM sound WHERE endDate IS NOT NULL)"
        ) { (Int($0.integer(0)), Int($0.integer(1))) }.first ?? (0, 0)
    }

    // MARK: Stars

    /// Stars a moment. A star belongs to its time; what it shows is the frame found there.
    func addStar(at date: Date) throws {
        try change(commit: .atOnce) { try database.run("INSERT OR IGNORE INTO star (date) VALUES (?)", date) }
    }

    func removeStars(from start: Date, to end: Date) throws {
        try change(commit: .atOnce) { try database.run("DELETE FROM star WHERE date >= ? AND date <= ?", start, end) }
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

    /// A moment that search found: the frame that shows it and the date it stands for.
    private typealias Candidate = (frame: FrameReference, date: Date)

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

    /// The text recognized in a frame, with the place of each line.
    func content(forFrame frameID: Int64) throws -> FrameContent? {
        guard let readingID = try database.query(
            "SELECT readingID FROM frame WHERE id = ? AND readingID IS NOT NULL", [frameID], map: { $0.integer(0) }
        ).first else { return nil }
        return try reading(id: readingID).flatMap(FrameContent.init)
    }

    /// Apps that have been recorded in front, most recently used first, by the name of their
    /// latest window in front.
    ///
    /// The apps are found by stepping through `span_windowApplication` from one app to the
    /// next, and each app's latest window in front by one search in it, so the cost grows with
    /// the number of apps rather than of windows.
    func applications() throws -> [(bundleID: String, name: String)] {
        try database.query(
            """
            WITH RECURSIVE recorded(bundleID) AS (
                SELECT MIN(json_extract(value, '$.bundleID')) FROM span WHERE kind = 'window'
                UNION ALL
                SELECT (
                    SELECT MIN(json_extract(value, '$.bundleID')) FROM span
                    WHERE kind = 'window' AND json_extract(value, '$.bundleID') > recorded.bundleID
                ) FROM recorded WHERE bundleID IS NOT NULL
            )
            SELECT recorded.bundleID, json_extract(span.value, '$.applicationName') FROM recorded
            JOIN span ON span.id = (
                SELECT id FROM span
                WHERE kind = 'window' AND json_extract(value, '$.bundleID') = recorded.bundleID
                    AND json_extract(value, '$.isFront') = 1
                ORDER BY startDate DESC LIMIT 1
            )
            ORDER BY span.startDate DESC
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
        try change {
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
    }

    /// The site kept for a host; `nil` when it was not asked for its icon yet.
    func site(host: String) throws -> SiteRecord? {
        try database.query("SELECT host, icon, checkedDate FROM site WHERE host = ?", [host]) {
            SiteRecord(host: $0.text(0), icon: $0.isNull(1) ? nil : $0.data(1), checkedDate: $0.date(2))
        }.first
    }

    /// Keeps what a site gave when it was asked for its icon, in place of what was kept before.
    func save(_ site: SiteRecord) throws {
        try change {
            try database.run(
                """
                INSERT INTO site (host, icon, checkedDate) VALUES (?, ?, ?)
                ON CONFLICT (host) DO UPDATE SET icon = excluded.icon, checkedDate = excluded.checkedDate
                """,
                site.host, site.icon, site.checkedDate
            )
        }
    }

    /// Finds moments by the words of their text, by app, or among the starred ones.
    ///
    /// Text is found passage by passage. The passages are ranked by the query's words
    /// (`WordIndex`) and, when the semantic index is at work, by meaning; the two
    /// orders are merged into one, and each passage leads to the moments that held it:
    /// frames that showed it, and windows that held it or are described by it. Each
    /// reading gives one result, at the last moment it was there. Pictures that the
    /// picture model takes to show what the query describes vote as a third order, each
    /// for the latest frame that shows it; pictures it is less sure of follow all of
    /// those, the likeliest first. A search by app alone
    /// or by period alone gives the latest frame of each stretch a window was in front. A
    /// starred search goes through the stars: each with the frame shown at its time, kept
    /// when the text of that moment holds every word.
    /// Each order gives as many as `orderLength`. With apps or a period, what falls inside
    /// them is worked out first (`scope(of:withPictures:)`), each order ranks only that, and
    /// each result is the last moment inside them.
    /// - Parameter related: Gives the passages closest in meaning to the query, best first and
    ///   as many as asked for, among the passages of the scope when there is one, as the
    ///   semantic index finds them. It runs while the scope is worked out and the words are
    ///   looked up, and is given the scope as a function to await once it needs it. Leave it
    ///   out to search by words alone.
    /// - Parameter pictures: Gives the recorded pictures most like what the query describes,
    ///   best first and as many as asked for, each with the latest frame inside the scope
    ///   that shows it, as the picture search finds them; it runs and is given the scope as
    ///   `related` is. Leave it out to search text alone.
    func search(
        _ query: SearchQuery, limit: Int = 300,
        related: (@concurrent @Sendable (_ limit: Int, _ scope: @escaping Scope) async throws -> [RelatedPassage])? = nil,
        pictures: (@concurrent @Sendable (_ limit: Int, _ scope: @escaping Scope) async throws -> [PictureMatch])? = nil
    ) async throws -> [SearchResult] {
        guard !query.isEmpty else { return [] }
        let terms = query.terms
        let candidates: [Candidate]
        var pictureBoxes: [Int64: CGRect] = [:]
        var uncertain: [Candidate] = []
        var passages: [Int64: Int64] = [:]
        if query.isStarredOnly {
            candidates = try await starredMoments(holding: terms, bundleIDs: query.bundleIDs, period: query.period, limit: limit)
        } else if terms.isEmpty {
            candidates = try latestFrameOfEachWindow(bundleIDs: query.bundleIDs, period: query.period, limit: limit)
        } else {
            // The queries' vectors are made while the scope is worked out; the orders wait for it.
            // The closures are `@concurrent`, so that they start off the library's actor, which
            // is busy with the scope.
            let working = Task { try self.scope(of: query, withPictures: pictures != nil) }
            let inside: Scope = { try await working.value }
            async let byMeaning = related?(Self.orderLength, inside) ?? []
            async let byPicture = pictures?(Self.orderLength, inside) ?? []
            let scope = try await working.value
            let byWords = try await wordIndex.passages(rankedBy: terms, limit: Self.orderLength, among: scope?.passages, in: self)
            let votes = Self.votes(of: [byWords, try await byMeaning.map(\.passageID)])
            let readings = try readings(holding: Self.order(of: votes), among: scope?.readings, limit: limit)
            let moments = try moments(of: readings.map(\.readingID), bundleIDs: query.bundleIDs, period: query.period)
            let found = readings.compactMap { reading in
                moments[reading.readingID].map {
                    (moment: SearchMoment(frame: $0.frame, date: $0.date, passageID: reading.passageID), votes: votes[reading.passageID] ?? 0)
                }
            }
            // A picture is shown where it was last seen inside the scope.
            let shown = try await byPicture.compactMap { match -> (moment: SearchMoment, probability: Float)? in
                match.appearances.first.map { (SearchMoment(frame: $0.frame, date: $0.frame.date, pictureBox: $0.box), match.probability) }
            }
            let fused = Self.fusing(
                text: found, pictures: shown.filter { $0.probability >= Self.surePictureProbability }.map(\.moment)
            )
            candidates = fused.map { ($0.frame, $0.date) }
            for moment in fused { passages[moment.frame.id] = moment.passageID }
            let unsure = shown.filter { $0.probability < Self.surePictureProbability }
                .sorted { $0.probability > $1.probability }.map(\.moment)
            let tail = Self.following(fused, with: unsure)
            uncertain = tail.map { ($0.frame, $0.date) }
            for moment in fused + tail { pictureBoxes[moment.frame.id] = moment.pictureBox }
        }
        // The same thing often stays on screen across many frames. A text result that looks
        // like one of the last few accepted is dropped. Starred moments are all kept, each
        // chosen on purpose, except that stars showing the same frame make one result.
        // Lines are marked in the frame shown, wherever the words were found, and only
        // when the frame shows every word: a result that came in by meaning, or by some
        // of the words, would be marked at whichever common word it shares with the query.
        let marked = terms.isEmpty ? [:] : try await recognizedText(ofFrames: candidates.map(\.frame.id), holdingEvery: terms)
        var results: [SearchResult] = []
        for (frame, date) in candidates where !results.contains(where: { $0.frame.id == frame.id }) {
            guard results.count < limit else { break }
            // Two pictures are two things to find, however alike the windows around them.
            let mayLookAlike = !terms.isEmpty && !query.isStarredOnly && pictureBoxes[frame.id] == nil
            let recent = results.suffix(Self.lookAlikeLookback)
            // The rule of the window needs no lines, so it is checked before the lines are matched.
            if mayLookAlike, recent.contains(where: { $0.showsSameWindow(shortlyBeside: frame) }) { continue }
            let lines = marked[frame.id].flatMap(FrameContent.init)?.lines ?? []
            let matches = WordIndex.lines(holdingAnyOf: terms, among: lines.map(\.text)).map { lines[$0].box }
            let result = SearchResult(
                frame: frame, date: date, matches: matches, pictureBox: pictureBoxes[frame.id], passageID: passages[frame.id]
            )
            if mayLookAlike, recent.contains(where: { $0.hasMatchOfSameSize(as: result) }) { continue }
            results.append(result)
        }
        // The pictures the model is less sure of come after everything else, beyond the limit.
        for (frame, date) in uncertain where !results.contains(where: { $0.frame.id == frame.id }) {
            results.append(SearchResult(frame: frame, date: date, matches: [], pictureBox: pictureBoxes[frame.id]))
        }
        return results
    }

    /// What each passage gets from the orders that found it. Each order votes by position
    /// alone (reciprocal rank fusion), because a word-match score and a similarity are not
    /// on one scale; a passage that two orders found rises above one that a single order found.
    nonisolated static func votes(of orders: [[Int64]]) -> [Int64: Double] {
        var votes: [Int64: Double] = [:]
        for order in orders {
            for (position, identifier) in order.enumerated() { votes[identifier, default: 0] += vote(at: position) }
        }
        return votes
    }

    /// The vote of one order for what stands at `position` in it, counted from zero.
    nonisolated static func vote(at position: Int) -> Double {
        1 / Double(fusionOffset + position + 1)
    }

    /// The identifiers with the most votes first.
    nonisolated static func order(of votes: [Int64: Double]) -> [Int64] {
        votes.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key > $1.key }.map(\.key)
    }

    /// Merges two orders of passages into one by their votes.
    nonisolated static func merging(_ first: [Int64], with second: [Int64]) -> [Int64] {
        order(of: votes(of: [first, second]))
    }

    /// Puts the moments found by text and the moments of pictures in one order.
    ///
    /// The pictures vote by position like the orders of passages do, and as one order: a
    /// moment has one vote from them, at the place of the best picture it shows, however
    /// many of the pictures it shows. Overlapping regions of one screen are stored as
    /// several pictures, and a vote for each would count the same evidence again and
    /// lift the moment above what two orders of text agree on. A moment found by text
    /// has the votes of the passage that led to it, and never more than the moment before
    /// it, so that text alone keeps the order it came in. A moment that both found has the
    /// votes of both, and shows the picture.
    /// - Parameters:
    ///   - text: The moments found by text, best first, each with the votes of its passage.
    ///   - pictures: The moments of the pictures, best first. A moment may come more than once.
    nonisolated static func fusing(text: [(moment: SearchMoment, votes: Double)], pictures: [SearchMoment]) -> [SearchMoment] {
        var moments: [SearchMoment] = []
        var votes: [Double] = []
        var places: [Int64: Int] = [:]
        var ceiling = Double.infinity
        for found in text where places[found.moment.frame.id] == nil {
            ceiling = min(ceiling, found.votes)
            places[found.moment.frame.id] = moments.count
            moments.append(found.moment)
            votes.append(ceiling)
        }
        var voted = Set<Int64>()
        for picture in pictures where voted.insert(picture.frame.id).inserted {
            let vote = vote(at: voted.count - 1)
            if let place = places[picture.frame.id] {
                votes[place] += vote
                moments[place].pictureBox = picture.pictureBox
            } else {
                places[picture.frame.id] = moments.count
                moments.append(picture)
                votes.append(vote)
            }
        }
        // Equal votes keep the order of arrival: text before pictures.
        return moments.indices.sorted { votes[$0] != votes[$1] ? votes[$0] > votes[$1] : $0 < $1 }.map { moments[$0] }
    }

    /// Those of `others` whose frames are not among `moments` and differ from each other.
    nonisolated static func following(_ moments: [SearchMoment], with others: [SearchMoment]) -> [SearchMoment] {
        var seen = Set(moments.map(\.frame.id))
        return others.filter { seen.insert($0.frame.id).inserted }
    }

    /// The readings that hold the passages, in the order of the best passage each holds.
    ///
    /// A passage that many readings hold brings in the latest of them first, and those in
    /// which it stood in front before those in which it stood behind. Each further reading
    /// of the same passage stands one place lower, so that the next passages are reached
    /// before the hundredth moment of the first.
    /// - Parameter scope: When given, only these readings count, and only they take places.
    /// - Returns: Each reading with the best of the passages it holds.
    private func readings(
        holding passageIDs: [Int64], among scope: IdentifierSet?, limit: Int
    ) throws -> [(readingID: Int64, passageID: Int64)] {
        guard !passageIDs.isEmpty else { return [] }
        // Every reading of every passage, by the passage's place, then in front before behind, then the latest.
        let uses = try database.query(
            """
            SELECT hit.key, use.readingID FROM json_each(?) AS hit JOIN readingPassage AS use ON use.passageID = hit.value
            ORDER BY hit.key, use.part = \(TextReading.Part.elsewhere.rawValue), use.readingID DESC
            """,
            [Self.jsonArray(passageIDs)]
        ) { (passage: Int($0.integer(0)), reading: $0.integer(1)) }
        var best: [Int64: (place: Int, passage: Int)] = [:]
        var passage = -1
        var further = 0
        for use in uses where scope?.contains(use.reading) != false {
            further = use.passage == passage ? further + 1 : 0
            passage = use.passage
            let place = use.passage + further
            let held = best[use.reading] ?? (place, use.passage)
            best[use.reading] = (min(held.place, place), min(held.passage, use.passage))
        }
        return best.sorted { $0.value.place != $1.value.place ? $0.value.place < $1.value.place : $0.key > $1.key }
            .prefix(limit).map { (readingID: $0.key, passageID: passageIDs[$0.value.passage]) }
    }

    /// What a search with apps or a period is kept to: the readings, passages and, when asked
    /// for, pictures that fall inside them. `nil` when the query has neither, so that nothing
    /// is worked out for a search of the whole library.
    ///
    /// The readings are those of the frames of the apps in the period, found through the
    /// apps' windows, and those that spans held in it: with apps, their windows'
    /// descriptions and text, found through the indexes of spans by app; with no apps,
    /// any span's. The passages are those the readings hold, and the pictures those the
    /// frames show, each read the cheaper way (`values(of:in:whereKeyIsIn:)`). A period alone
    /// that holds every frame and the start of every span leaves nothing out, and is no scope.
    func scope(of query: SearchQuery, withPictures: Bool) throws -> SearchScope? {
        guard !query.bundleIDs.isEmpty || query.period != nil else { return nil }
        if query.bundleIDs.isEmpty, let period = query.period {
            let reach = try database.query(
                """
                SELECT MIN((SELECT MIN(date) FROM frame), (SELECT MIN(startDate) FROM span)),
                    MAX((SELECT MAX(date) FROM frame), (SELECT MAX(startDate) FROM span))
                """
            ) { row in row.isNull(0) || row.isNull(1) ? nil : (first: row.date(0), last: row.date(1)) }
            if let reach = reach.first ?? nil, period.start <= reach.first, period.end >= reach.last { return nil }
        }
        let apps: [(any SQLiteBindable)?] = query.bundleIDs.sorted()
        let places = apps.indices.map { "?\($0 + 4)" }.joined(separator: ", ")
        // ?1 and ?2 are the period, ?3 the present (the end of a span still open), the apps after.
        let bindings: [(any SQLiteBindable)?] = [query.period?.start ?? .distantPast, query.period?.end ?? .distantFuture, Date()] + apps
        var frames = IdentifierSet()
        var readings = IdentifierSet()
        _ = try database.query(
            apps.isEmpty
                ? "SELECT id, readingID FROM frame WHERE date BETWEEN ?1 AND ?2"
                : """
                SELECT frame.id, frame.readingID FROM span AS window JOIN frame ON frame.windowSpanID = window.id
                WHERE window.kind = 'window' AND json_extract(window.value, '$.bundleID') IN (\(places))
                    AND window.startDate <= ?2 AND COALESCE(window.endDate, ?3) >= ?1 AND frame.date BETWEEN ?1 AND ?2
                """,
            // The frames of any app need only the period.
            apps.isEmpty ? Array(bindings.prefix(2)) : bindings
        ) { row in
            frames.insert(row.integer(0))
            if let reading = row.optionalInteger(1) { readings.insert(reading) }
        }
        _ = try database.query(
            apps.isEmpty
                ? """
                SELECT json_extract(value, '$.reading') FROM span
                WHERE startDate <= ?2 AND COALESCE(endDate, ?3) >= ?1 AND json_extract(value, '$.reading') IS NOT NULL
                """
                : ["window", WindowContentSource.kind].map { kind in
                    """
                    SELECT json_extract(value, '$.reading') FROM span
                    WHERE kind = '\(kind)' AND json_extract(value, '$.bundleID') IN (\(places))
                        AND startDate <= ?2 AND COALESCE(endDate, ?3) >= ?1 AND json_extract(value, '$.reading') IS NOT NULL
                    """
                }.joined(separator: " UNION ALL "),
            bindings
        ) { readings.insert($0.integer(0)) }
        return SearchScope(
            bundleIDs: query.bundleIDs, period: query.period, readings: readings,
            passages: try values(of: "passageID", in: "readingPassage", whereKeyIsIn: readings, key: "readingID"),
            pictures: withPictures ? try values(of: "pictureID", in: "framePicture", whereKeyIsIn: frames, key: "frameID") : nil
        )
    }

    /// The values of a column in the rows of a table whose key is one of `keys`; the key
    /// leads the table's primary key. They are read the cheaper of two ways: by looking up
    /// each key, or by reading the whole table once and passing over the rows of other keys.
    /// A look-up costs about as much as reading the rows of `scanCostOfALookUp` keys, so the
    /// table is read whole when the keys asked for are more than that share of all keys.
    private func values(of column: String, in table: String, whereKeyIsIn keys: IdentifierSet, key: String) throws -> IdentifierSet {
        var values = IdentifierSet()
        let count = keys.count
        guard count > 0 else { return values }
        let highest = try database.query("SELECT MAX(\(key)) FROM \(table)") { $0.optionalInteger(0) }.first.flatMap { $0 } ?? 0
        if Double(count) * Self.scanCostOfALookUp >= Double(highest) {
            _ = try database.query("SELECT \(key), \(column) FROM \(table)") { row in
                if keys.contains(row.integer(0)) { values.insert(row.integer(1)) }
            }
        } else {
            _ = try database.query(
                "SELECT row.\(column) FROM json_each(?) AS asked JOIN \(table) AS row ON row.\(key) = asked.value",
                [Self.jsonArray(keys.identifiers)]
            ) { values.insert($0.integer(0)) }
        }
        return values
    }

    /// The text recognized in each of the frames whose text holds every word, by frame.
    private func recognizedText(ofFrames frameIDs: [Int64], holdingEvery terms: [String]) async throws -> [Int64: TextReading] {
        let uses = try database.query(
            """
            SELECT frame.id, use.passageID FROM json_each(?) AS asked JOIN frame ON frame.id = asked.value
            JOIN reading ON reading.id = frame.readingID JOIN readingPassage AS use ON use.readingID = reading.id
            WHERE reading.source = ? AND reading.layout IS NOT NULL
            """,
            [Self.jsonArray(frameIDs), TextReading.Source.recognition.rawValue]
        ) { ($0.integer(0), $0.integer(1)) }
        var holding = Set(uses.map(\.0))
        for (word, term) in terms.enumerated() where !holding.isEmpty {
            let passages = try await wordIndex.passages(
                holding: term, asPrefix: word == terms.count - 1, among: Array(Set(uses.filter { holding.contains($0.0) }.map(\.1))), in: self
            )
            holding = Set(uses.filter { passages.contains($0.1) }.map(\.0))
        }
        guard !holding.isEmpty else { return [:] }
        var readings: [Int64: (layout: Data, passages: [TextReading.Passage])] = [:]
        _ = try database.query(
            """
            SELECT frame.id, reading.layout, use.part, passage.text FROM json_each(?) AS asked JOIN frame ON frame.id = asked.value
            JOIN reading ON reading.id = frame.readingID JOIN readingPassage AS use ON use.readingID = reading.id
            JOIN passage ON passage.id = use.passageID
            ORDER BY frame.id, use.position
            """,
            [Self.jsonArray(Array(holding))]
        ) { row in
            let passage = TextReading.Passage(part: TextReading.Part(rawValue: row.integer(2)) ?? .elsewhere, text: row.text(3))
            readings[row.integer(0), default: (row.data(1), [])].passages.append(passage)
        }
        return readings.mapValues { TextReading(source: .recognition, passages: $0.passages, layout: $0.layout) }
    }

    /// The moment each reading stands for: the last frame of the apps asked for that showed
    /// it, or the last moment a window of those apps held it or was described by it,
    /// within the period when one is asked for. A reading with no such moment that can be
    /// viewed is left out.
    private func moments(of readingIDs: [Int64], bundleIDs: Set<String>, period: DateInterval? = nil) throws -> [Int64: Candidate] {
        guard !readingIDs.isEmpty else { return [:] }
        let identifiers = Self.jsonArray(readingIDs)
        let applications: [(any SQLiteBindable)?] = bundleIDs.sorted()
        let places = applications.map { _ in "?" }.joined(separator: ", ")
        let now = Date()
        let start = period?.start ?? .distantPast
        let end = period?.end ?? .distantFuture
        var moments: [Int64: Candidate] = [:]
        let frames = try database.query(
            """
            SELECT \(Self.frameColumns), found.value FROM json_each(?1) AS found
            JOIN frame ON frame.id = (
                SELECT MAX(shown.id) FROM frame AS shown
                \(applications.isEmpty ? "" : "JOIN span AS shownWindow ON shownWindow.id = shown.windowSpanID")
                WHERE shown.readingID = found.value AND shown.date BETWEEN ?2 AND ?3
                \(applications.isEmpty ? "" : "AND json_extract(shownWindow.value, '$.bundleID') IN (\(places))")
            )
            \(Self.frameJoins)
            """,
            [identifiers, start, end] + applications
        ) { (Self.frameReference($0), $0.integer(Self.frameColumnCount)) }
        for (frame, readingID) in frames { moments[readingID] = (frame, frame.date) }
        // Of the spans that name a reading, the latest of a window in front stands for it.
        let spans = try database.query(
            """
            SELECT found.value, span.id, MIN(COALESCE(span.endDate, ?4), ?3) FROM json_each(?1) AS found
            JOIN span ON span.id = (
                SELECT id FROM span WHERE json_extract(value, '$.reading') = found.value
                    AND startDate <= ?3 AND COALESCE(endDate, ?4) >= ?2
                    \(applications.isEmpty ? "" : "AND json_extract(value, '$.bundleID') IN (\(places))")
                ORDER BY COALESCE(json_extract(value, '$.isFront'), 0) DESC, id DESC LIMIT 1
            )
            """,
            [identifiers, start, end, now] + applications
        ) { ($0.integer(0), $0.integer(1), $0.date(2)) }
        for (readingID, spanID, endDate) in spans where moments[readingID] == nil {
            // A window in front has frames of its own; any other was on screen at its end.
            let ownFrame = try database.query(
                """
                SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
                WHERE frame.windowSpanID = ? AND frame.date BETWEEN ? AND ? ORDER BY frame.id DESC LIMIT 1
                """,
                [spanID, start, end], map: Self.frameReference
            ).first
            guard let frame = try ownFrame ?? frame(at: endDate), frame.date >= start else { continue }
            moments[readingID] = (frame, frame.date)
        }
        return moments
    }

    /// The latest frame of each stretch a window of the given apps (of any app, when none
    /// is given) was in front, within the period when one is given, newest first.
    private func latestFrameOfEachWindow(bundleIDs: Set<String>, period: DateInterval?, limit: Int) throws -> [Candidate] {
        let applications: [(any SQLiteBindable)?] = bundleIDs.sorted()
        let start = period?.start ?? .distantPast
        let end = period?.end ?? .distantFuture
        return try database.query(
            """
            SELECT \(Self.frameColumns) FROM span AS latest
            JOIN frame ON frame.id = (SELECT MAX(id) FROM frame WHERE windowSpanID = latest.id AND date BETWEEN ? AND ?)
            \(Self.frameJoins)
            WHERE latest.kind = 'window' AND latest.startDate <= ? AND COALESCE(latest.endDate, ?) >= ?
                \(applications.isEmpty ? "" : "AND json_extract(latest.value, '$.bundleID') IN (\(applications.map { _ in "?" }.joined(separator: ", ")))")
            ORDER BY frame.date DESC LIMIT ?
            """,
            [start, end, end, end, start] + applications + [limit]
        ) {
            let frame = Self.frameReference($0)
            return (frame, frame.date)
        }
    }

    /// The starred moments, newest first, each with the frame shown at its time. With words,
    /// only those whose text holds every word: the text is what was recognized in that
    /// frame, what the window in front held at that time, and that window's description.
    private func starredMoments(
        holding terms: [String], bundleIDs: Set<String>, period: DateInterval?, limit: Int
    ) async throws -> [Candidate] {
        let applications: [(any SQLiteBindable)?] = bundleIDs.sorted()
        let during: [(any SQLiteBindable)?] = [period?.start ?? .distantPast, period?.end ?? .distantFuture]
        let stars = try database.query(
            """
            SELECT \(Self.frameColumns), star.date, frame.readingID, json_extract(window.value, '$.reading'), (
                SELECT json_extract(value, '$.reading') FROM span
                WHERE kind = '\(WindowContentSource.kind)' AND startDate <= star.date AND (endDate IS NULL OR endDate >= star.date)
                ORDER BY startDate DESC LIMIT 1
            )
            FROM star JOIN frame ON frame.id = (
                SELECT shown.id FROM frame AS shown
                JOIN chunk AS shownChunk ON shownChunk.id = shown.chunkID
                WHERE shown.date <= star.date
                    AND shownChunk.displayID = COALESCE(\(Self.activeDisplay(at: "star.date")), shownChunk.displayID)
                ORDER BY shown.date DESC LIMIT 1
            )
            \(Self.frameJoins)
            WHERE star.date BETWEEN ? AND ?
            \(applications.isEmpty ? "" : "AND json_extract(window.value, '$.bundleID') IN (\(applications.map { _ in "?" }.joined(separator: ", ")))")
            ORDER BY star.date DESC
            """,
            during + applications
        ) { row -> (Candidate, [Int64]) in
            let first = Self.frameColumnCount
            return ((Self.frameReference(row), row.date(first)), (1...3).compactMap { row.optionalInteger(first + $0) })
        }
        guard !terms.isEmpty else { return stars.prefix(limit).map(\.0) }
        // The words of a star's moment may stand in any passage of any of its readings.
        let uses = try database.query(
            "SELECT use.readingID, use.passageID FROM json_each(?) AS asked JOIN readingPassage AS use ON use.readingID = asked.value",
            [Self.jsonArray(Array(Set(stars.flatMap(\.1))))]
        ) { ($0.integer(0), $0.integer(1)) }
        var held: [Int: Set<Int>] = [:]
        for (word, term) in terms.enumerated() {
            let passages = try await wordIndex.passages(
                holding: term, asPrefix: word == terms.count - 1, among: Array(Set(uses.map(\.1))), in: self
            )
            let readings = Set(uses.filter { passages.contains($0.1) }.map(\.0))
            for (index, star) in stars.enumerated() where !readings.isDisjoint(with: star.1) { held[index, default: []].insert(word) }
        }
        return stars.indices.filter { held[$0]?.count == terms.count }.prefix(limit).map { stars[$0].0 }
    }

    /// Identifiers as one JSON array, so that a statement is the same whatever their number.
    private static func jsonArray(_ identifiers: [Int64]) -> String {
        "[" + identifiers.map(String.init).joined(separator: ",") + "]"
    }

    /// The constant of reciprocal rank fusion: how quickly an order's vote falls with position
    /// (60, as published by Cormack, Clarke and Büttcher, 2009).
    private static let fusionOffset = 60
    /// How many each order brings into the merge: passages by words, passages by meaning
    /// and pictures alike.
    static let orderLength = 100
    /// Gives the scope of a search once it is worked out (`nil` for the whole library).
    typealias Scope = @Sendable () async throws -> SearchScope?
    /// How many keys' rows can be read in a pass over a whole table for the cost of looking
    /// up one key. Measured on a library of 60,000 frames, for `readingPassage` and
    /// `framePicture` (a few rows for each key): the two ways cost the same when about a
    /// third of the keys are asked for.
    private static let scanCostOfALookUp: Double = 3

    /// A picture match at or above this probability, the picture model's own point between
    /// "belongs to the query" and "does not", joins the merged order; one below it follows.
    private static let surePictureProbability: Float = 0.5

    /// How many of the latest accepted search results a new one is compared with.
    private static let lookAlikeLookback = 20

    func statistics() throws -> LibraryStatistics {
        let earliest = try database.query(
            "SELECT MIN(startDate) FROM (SELECT startDate FROM chunk UNION ALL SELECT startDate FROM sound)"
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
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

    // MARK: Word index

    /// Brings the index of the passages' words up to date, so that the next search does
    /// not have to.
    func indexWords() async throws {
        try await wordIndex.bringUpToDate(with: self)
    }

    /// How far the index of words has come, while it lacks so many passages that searches
    /// are answered without them; `nil` when searches see every passage.
    func wordIndexProgress() async -> WordIndex.Progress? {
        await wordIndex.progress
    }

    func passageCount(after identifier: Int64) throws -> Int {
        Int(try database.query("SELECT COUNT(*) FROM passage WHERE id > ?", [identifier]) { $0.integer(0) }.first ?? 0)
    }

    /// How far the passages have come, for a store made from them. The changes gathered are
    /// committed first, and the store is given the passages up to these marks only
    /// (`passages(after:upTo:limit:)`): a passage that is lost when the app stops without
    /// notice gives its identifier to the next one, and a store that held it would take
    /// its words or its vector for the other's.
    func passageMarks() throws -> WordIndex.Marks {
        try commit()
        let last = try database.query("SELECT seq FROM sqlite_sequence WHERE name = 'passage'") { $0.integer(0) }.first ?? 0
        return WordIndex.Marks(lastIdentifier: last, removalCount: passageRemovalCount)
    }

    func passages(after identifier: Int64, upTo last: Int64, limit: Int) throws -> [(id: Int64, text: String)] {
        try database.query("SELECT id, text FROM passage WHERE id > ? AND id <= ? ORDER BY id LIMIT ?", [identifier, last, limit]) {
            ($0.integer(0), $0.text(1))
        }
    }

    func passages(identifiers: [Int64]) throws -> [(id: Int64, text: String)] {
        try database.query(
            "SELECT passage.id, passage.text FROM json_each(?) AS asked JOIN passage ON passage.id = asked.value",
            [Self.jsonArray(identifiers)]
        ) { ($0.integer(0), $0.text(1)) }
    }

    /// The hash of each passage that is still there, by its row.
    func passageHashes(identifiers: [Int64]) throws -> [Int64: Data] {
        Dictionary(uniqueKeysWithValues: try database.query(
            "SELECT passage.id, passage.hash FROM json_each(?) AS asked JOIN passage ON passage.id = asked.value",
            [Self.jsonArray(identifiers)]
        ) { ($0.integer(0), $0.data(1)) })
    }

    func passageIdentifiers(after identifier: Int64, upTo last: Int64, limit: Int) throws -> [Int64] {
        try database.query("SELECT id FROM passage WHERE id > ? AND id <= ? ORDER BY id LIMIT ?", [identifier, last, limit]) { $0.integer(0) }
    }

    /// Deletes the passages that no reading holds any more.
    private func deleteUnusedPassages() throws {
        try database.run("DELETE FROM passage WHERE id NOT IN (SELECT passageID FROM readingPassage)")
        if try database.query("SELECT changes()", map: { $0.integer(0) }).first ?? 0 > 0 { passageRemovalCount += 1 }
    }

    // MARK: Pictures

    /// Makes the stored pictures those that `provenance` makes: pictures stored from other
    /// files or by other code are deleted, and every frame waits to be looked at again.
    func preparePictures(for provenance: Provenance, dimension: Int) throws {
        let name = provenance.description
        let current = try database.query("SELECT value FROM property WHERE name = 'pictureProvenance'") { $0.text(0) }.first
        if current != name {
            pictureVectors = nil
            try change(commit: .atOnce) {
                try database.execute("DELETE FROM picture")
                try database.run("UPDATE frame SET pictureState = ? WHERE pictureState != ?", FramePictureState.notLookedAt.rawValue, FramePictureState.notLookedAt.rawValue)
                try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('pictureProvenance', ?)", name)
            }
            try giveBackFreePages()
        }
        let others = (try? FileManager.default.contentsOfDirectory(at: location.pictureVectorsDirectory, includingPropertiesForKeys: nil)) ?? []
        for other in others where other.lastPathComponent != name { try? FileManager.default.removeItem(at: other) }
        if pictureVectors?.dimension != dimension {
            pictureVectors = try VectorStore(
                directory: location.pictureVectorsDirectory.appending(path: name, directoryHint: .isDirectory), format: .halfFloats, dimension: dimension
            )
        }
        try reconcilePictureVectors()
    }

    /// Makes the pictures and the vectors in the files those of each other. The two are
    /// written one after the other, so the app can stop between them: a vector whose
    /// picture is gone is removed, and a picture whose vector is gone is deleted, and the
    /// frames that showed it wait to be looked at again.
    private func reconcilePictureVectors() throws {
        guard let pictureVectors else { return }
        let stored = pictureVectors.storedIdentifiers
        let known = Set(try database.query("SELECT id FROM picture") { $0.integer(0) })
        try pictureVectors.remove(identifiers: stored.subtracting(known))
        let lost = known.subtracting(stored)
        guard !lost.isEmpty else { return }
        logger.error("\(lost.count) pictures had no vector and are made again.")
        try change(commit: .atOnce) {
            for id in lost {
                try database.run(
                    "UPDATE frame SET pictureState = ? WHERE id IN (SELECT frameID FROM framePicture WHERE pictureID = ?)",
                    FramePictureState.notLookedAt.rawValue, id
                )
                try database.run("DELETE FROM picture WHERE id = ?", id)
            }
        }
    }

    /// Which of the hashes belong to pictures that are stored.
    func knownPictures(amongHashes hashes: [Data]) throws -> Set<Data> {
        var known = Set<Data>()
        for hash in Set(hashes) where try !database.query("SELECT 1 FROM picture WHERE hash = ?", [hash], map: { _ in true }).isEmpty {
            known.insert(hash)
        }
        return known
    }

    /// Records the pictures a frame shows, each picture once in the library, and that the
    /// frame was looked at. A picture given without its vector must be stored already; one
    /// that is not, because its last frame was deleted meanwhile, leaves the frame waiting.
    func setPictures(_ pictures: [FramePicture], forFrame frameID: Int64) throws {
        guard let pictureVectors else { throw PictureStorageError.notPrepared }
        let vectorSize = pictureVectors.dimension * pictureVectors.format.componentSize
        guard pictures.allSatisfy({ $0.vector == nil || $0.vector?.count == vectorSize }) else { throw PictureStorageError.vectorOfAnotherSize }
        try change {
            var state = FramePictureState.lookedAt
            var new: [(identifier: Int64, vector: Data)] = []
            func identifier(of picture: FramePicture) throws -> Int64? {
                try database.query("SELECT id FROM picture WHERE hash = ?", [picture.hash], map: { $0.integer(0) }).first
            }
            try database.run("DELETE FROM framePicture WHERE frameID = ?", frameID)
            for picture in pictures {
                var id = try identifier(of: picture)
                if id == nil, let vector = picture.vector {
                    try database.run("INSERT INTO picture (hash) VALUES (?)", picture.hash)
                    id = database.lastInsertedRowID
                    new.append((database.lastInsertedRowID, vector))
                }
                guard let id else {
                    state = .notLookedAt
                    continue
                }
                try database.run(
                    "INSERT OR IGNORE INTO framePicture (frameID, pictureID, box) VALUES (?, ?, ?)", frameID, id, FramePicture.packed(picture.box)
                )
            }
            try database.run("UPDATE frame SET pictureState = ? WHERE id = ?", state.rawValue, frameID)
            // Last, when nothing else of the change can fail: the files do not undo with it.
            try pictureVectors.append(new)
        }
    }

    func setPictureState(_ state: FramePictureState, forFrame frameID: Int64) throws {
        try change { try database.run("UPDATE frame SET pictureState = ? WHERE id = ?", state.rawValue, frameID) }
    }

    /// Frames in sealed chunks that nobody has looked at for pictures, from one chunk, in the
    /// order the chunk holds them, so that the chunk is decoded once for all of them: the
    /// chunk that holds the newest of them. With `since`, only frames captured from then on count.
    func framesAwaitingPictures(limit: Int, since: Date? = nil) throws -> [FrameReference] {
        let bound = Self.frameBound(since)
        return try database.query(
            """
            SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
            WHERE frame.pictureState = 0 \(bound.condition) AND frame.chunkID = (
                SELECT frame.chunkID FROM frame JOIN chunk ON chunk.id = frame.chunkID AND chunk.isSealed = 1
                WHERE frame.pictureState = 0 \(bound.condition) ORDER BY frame.id DESC LIMIT 1
            )
            ORDER BY frame.chunkIndex LIMIT ?
            """,
            bound.values + bound.values + [limit as (any SQLiteBindable)?],
            map: Self.frameReference
        )
    }

    /// How many frames were looked at for pictures, out of how many there are.
    func pictureProgress() throws -> (lookedAt: Int, total: Int) {
        try database.query("SELECT (SELECT COUNT(*) FROM frame WHERE pictureState != 0), (SELECT COUNT(*) FROM frame)") {
            (Int($0.integer(0)), Int($0.integer(1)))
        }.first ?? (0, 0)
    }


    /// The pictures most like `query`, the vector of a description, best first, each with the
    /// cosine of the two vectors. With `among`, only those pictures are ranked.
    func pictures(nearestTo query: [Float], limit: Int, among allowed: IdentifierSet? = nil) throws -> [(pictureID: Int64, cosine: Float)] {
        guard let pictureVectors else { return [] }
        let nearest = pictureVectors.nearest(to: query, limit: limit, among: allowed)
        if pictureVectors.hasDamage {
            let removed = try pictureVectors.verify()
            logger.error("Removed \(removed) vectors of pictures that were not what was written.")
            try reconcilePictureVectors()
        }
        return nearest.map { ($0.identifier, $0.score) }
    }

    /// The frames in sealed chunks that show each picture, the latest first, `limit` at most
    /// for each: of the given apps (of any app, when none is given), within the period when
    /// one is given.
    func appearances(
        ofPictures pictureIDs: [Int64], bundleIDs: Set<String> = [], period: DateInterval? = nil, limit: Int
    ) throws -> [Int64: [PictureAppearance]] {
        var appearances: [Int64: [PictureAppearance]] = [:]
        let apps = bundleIDs.sorted()
        let inApps = apps.isEmpty ? "" : "AND json_extract(window.value, '$.bundleID') IN (\(apps.map { _ in "?" }.joined(separator: ", ")))"
        let during: [(any SQLiteBindable)?] = [period?.start ?? .distantPast, period?.end ?? .distantFuture]
        for pictureID in pictureIDs {
            appearances[pictureID] = try database.query(
                """
                SELECT \(Self.frameColumns), shown.box FROM framePicture AS shown JOIN frame ON frame.id = shown.frameID \(Self.frameJoins)
                WHERE shown.pictureID = ? AND frame.date BETWEEN ? AND ? \(inApps) ORDER BY shown.frameID DESC LIMIT ?
                """,
                [pictureID] + during + apps + [limit]
            ) { PictureAppearance(frame: Self.frameReference($0), box: FramePicture.unpacked($0.data(Self.frameColumnCount))) }
        }
        return appearances
    }

    // MARK: Sound

    /// Stores the row of a sound file that is about to be written, and returns it with the
    /// place of its file.
    func beginSound(at startDate: Date) throws -> SoundRecord {
        try change(commit: .atOnce) {
            try database.run("INSERT INTO sound (relativePath, startDate) VALUES ('', ?)", startDate)
            let id = try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
            let relativePath = location.soundRelativePath(id: id, startDate: startDate)
            try database.run("UPDATE sound SET relativePath = ? WHERE id = ?", relativePath, id)
            return SoundRecord(id: id, relativePath: relativePath, startDate: startDate)
        }
    }

    /// Notes that a sound file is complete on disk.
    func endSound(id: Int64, at endDate: Date, byteCount: Int64) throws {
        try change(commit: .atOnce) {
            try database.run("UPDATE sound SET endDate = MAX(?, startDate), byteCount = ? WHERE id = ?", endDate, byteCount, id)
        }
    }

    /// Deletes a sound and its file, for one that holds nothing.
    func deleteSound(id: Int64) throws {
        guard let path = try database.query("SELECT relativePath FROM sound WHERE id = ?", [id], map: { $0.text(0) }).first else { return }
        try change(commit: .atOnce) {
            try database.run("DELETE FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') = ?", id)
            try database.run("DELETE FROM sound WHERE id = ?", id)
            try deleteOrphanedRows()
        }
        try? FileManager.default.removeItem(at: location.soundURL(relativePath: path))
    }

    /// The sounds that hold any moment from `start` to `end`, oldest first. A sound still
    /// being recorded has no end yet and holds every moment after its start.
    func sounds(from start: Date, to end: Date) throws -> [SoundRecord] {
        try database.query(
            "SELECT id, relativePath, startDate, endDate FROM sound WHERE startDate < ? AND (endDate IS NULL OR endDate > ?) ORDER BY startDate, id",
            [end, start]
        ) { SoundRecord(id: $0.integer(0), relativePath: $0.text(1), startDate: $0.date(2), endDate: $0.isNull(3) ? nil : $0.date(3)) }
    }

    /// The sounds whose files were being written when the app last stopped.
    func unendedSounds() throws -> [SoundRecord] {
        try database.query("SELECT id, relativePath, startDate FROM sound WHERE endDate IS NULL ORDER BY id") {
            SoundRecord(id: $0.integer(0), relativePath: $0.text(1), startDate: $0.date(2))
        }
    }

    /// The oldest sounds not yet transcribed to their end, whether complete or still being
    /// recorded, from the one after `after` on.
    func soundsAwaitingText(after: Int64 = 0, limit: Int) throws -> [SoundRecord] {
        try database.query(
            "SELECT id, relativePath, startDate, endDate FROM sound WHERE textState = 0 AND id > ? ORDER BY id LIMIT ?", [after, limit]
        ) { SoundRecord(id: $0.integer(0), relativePath: $0.text(1), startDate: $0.date(2), endDate: $0.isNull(3) ? nil : $0.date(3)) }
    }

    /// The sound `id`, when it waits to be transcribed.
    func soundAwaitingText(id: Int64) throws -> SoundRecord? {
        try database.query("SELECT id, relativePath, startDate, endDate FROM sound WHERE textState = 0 AND id = ?", [id]) {
            SoundRecord(id: $0.integer(0), relativePath: $0.text(1), startDate: $0.date(2), endDate: $0.isNull(3) ? nil : $0.date(3))
        }.first
    }

    /// Where each track of a sound has been transcribed to, in samples from its start: the
    /// end of its last window.
    func transcribedEnds(ofSound soundID: Int64) throws -> [SoundTrack: Int] {
        var ends: [SoundTrack: Int] = [:]
        try database.query("SELECT track, MAX(end) FROM soundWindow WHERE soundID = ? GROUP BY track", [soundID]) {
            (SoundTrack(rawValue: $0.text(0)), Int($0.integer(1)))
        }.forEach { track, end in
            if let track { ends[track] = end }
        }
        return ends
    }

    /// Notes that a sound was transcribed to its end, or that its file cannot be read.
    func setTextState(_ state: TextState, forSound soundID: Int64) throws {
        try change { try database.run("UPDATE sound SET textState = ? WHERE id = ?", state.rawValue, soundID) }
    }

    /// Makes the stored speech that which `provenance` writes: every sound waits to be
    /// transcribed again from its start. What was transcribed before stays until the window
    /// it was said in is transcribed again.
    func prepareSpeech(for provenance: Provenance) throws {
        let name = provenance.description
        let current = try database.query("SELECT value FROM property WHERE name = 'speechProvenance'") { $0.text(0) }.first
        guard current != name else { return }
        try change(commit: .atOnce) {
            try database.run("DELETE FROM soundWindow")
            try database.run("UPDATE sound SET textState = ? WHERE textState != ?", TextState.notRead.rawValue, TextState.notRead.rawValue)
            try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('speechProvenance', ?)", name)
        }
    }

    /// Stores what was said in one window of a track of a sound, each stretch as a span of the
    /// activity log that names its reading, and notes that the window was transcribed. Speech stored before for the track and said within
    /// the window is replaced. Nothing is stored for a sound that was deleted meanwhile, nor
    /// speech that other files or code wrote than the library's speech is now from
    /// (`prepareSpeech`). Returns whether the speech was stored.
    /// Statements write the kind `speech` out, so that the index of speech by sound applies.
    @discardableResult
    func setSpeech(
        _ speech: [HeardSpeech], in window: TranscribedWindow, of sound: SoundRecord, deviceID: Int64, provenance: Provenance,
        source: String
    ) throws -> Bool {
        try change {
            guard try isCurrent(provenance, forSound: sound.id) else { return false }
            let rate = Double(SoundTrack.sampleRate)
            let start = sound.startDate.addingTimeInterval(Double(window.range.lowerBound) / rate)
            let end = sound.startDate.addingTimeInterval(Double(window.range.upperBound) / rate)
            let replaced = try database.query(
                """
                SELECT COUNT(*) FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') = ? AND identifier = ?
                    AND startDate >= ? AND startDate < ?
                """,
                [sound.id, window.track.rawValue, start, end]
            ) { $0.integer(0) }.first ?? 0
            try database.run(
                """
                DELETE FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') = ? AND identifier = ?
                    AND startDate >= ? AND startDate < ?
                """,
                sound.id, window.track.rawValue, start, end
            )
            for heard in speech {
                let readingID = try Self.store(TextReading(speech: heard.text), in: database)
                let value = SpeechValue(reading: readingID, sound: sound.id, provenance: provenance.description, echoCanceller: heard.echoCanceller)
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    SpanRecord.speechKind, deviceID, heard.startDate, max(heard.endDate, heard.startDate), heard.resolution, heard.track.rawValue,
                    StateReading.encoded(value), source, UUID()
                )
            }
            try database.run(
                "INSERT OR REPLACE INTO soundWindow (soundID, track, start, end) VALUES (?, ?, ?, ?)",
                sound.id, window.track.rawValue, window.range.lowerBound, window.range.upperBound
            )
            if replaced > 0 { try deleteOrphanedRows() }
            return true
        }
    }

    /// The text of the sentences heard on one track of a sound that overlap `start` to `end`,
    /// in order.
    func speech(ofSound soundID: Int64, track: SoundTrack, from start: Date, to end: Date) throws -> [String] {
        let readings = try database.query(
            """
            SELECT json_extract(value, '$.reading') FROM span
            WHERE kind = 'speech' AND json_extract(value, '$.sound') = ? AND identifier = ? AND startDate < ? AND endDate > ?
            ORDER BY startDate
            """,
            [soundID, track.rawValue, end, start]
        ) { $0.integer(0) }
        return try readings.compactMap { try Self.reading(id: $0, in: database)?.text(of: .speech) }
    }

    /// Notes that every window of a complete sound was transcribed, unless the library's
    /// speech is now from other files or code than `provenance`. Returns whether it was noted.
    @discardableResult
    func finishSpeech(forSound soundID: Int64, provenance: Provenance) throws -> Bool {
        try change {
            guard try isCurrent(provenance, forSound: soundID) else { return false }
            try database.run("UPDATE sound SET textState = ? WHERE id = ?", TextState.read.rawValue, soundID)
            return true
        }
    }

    /// Whether the sound is still there and the library's speech is from `provenance`.
    private func isCurrent(_ provenance: Provenance, forSound soundID: Int64) throws -> Bool {
        try !database.query("SELECT 1 FROM sound WHERE id = ?", [soundID], map: { _ in true }).isEmpty
            && database.query("SELECT value FROM property WHERE name = 'speechProvenance'", map: { $0.text(0) }).first
                == provenance.description
    }

    // MARK: Activity log

    /// The row of a device, made on first use. A device is known by the identifier of its
    /// hardware; its name is a value that changes and is recorded in spans.
    func deviceID(identifier: String, model: String) throws -> Int64 {
        try change { try database.run("INSERT OR IGNORE INTO device (identifier, model) VALUES (?, ?)", identifier, model) }
        return try database.query("SELECT id FROM device WHERE identifier = ?", [identifier]) { $0.integer(0) }.first ?? 0
    }

    /// Stores a span and returns its identifier. A span that still holds has no end date.
    @discardableResult
    func insert(_ span: SpanRecord) throws -> Int64 {
        try change {
            // A window's description is text like any other: it is stored as a reading,
            // which the span names, so that search finds the window by it.
            let value = span.kind == SpanRecord.windowKind ? try Self.describing(span.value, in: database) : span.value
            try database.run(
                """
                INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                VALUES (NULLIF(?, 0), ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                span.id, span.kind, span.deviceID, span.startDate, span.endDate, span.resolution, span.identifier, value, span.source,
                span.uuid
            )
            return try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
        }
    }

    /// Ends a span. Its resolution becomes the coarser of its start's and its end's.
    func endSpan(id: Int64, at date: Date, resolution: TimeInterval) throws {
        try change {
            try database.run(
                "UPDATE span SET endDate = MAX(?, startDate), resolution = MAX(resolution, ?) WHERE id = ? AND endDate IS NULL",
                date, resolution, id
            )
        }
    }

    func insert(_ event: EventRecord) throws {
        try change {
            try database.run(
                "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, ?, ?)",
                event.kind, event.deviceID, event.date, event.identifier, event.value, event.source
            )
        }
    }

    /// Notes that the activity log was writing at `checkpoint`, for `resumeActivity` to
    /// find after a launch.
    func setActivityCheckpoint(_ checkpoint: ActivityCheckpoint) throws {
        try change {
            try database.run(
                "INSERT OR REPLACE INTO property (name, value) VALUES ('activityCheckpoint', ?)",
                "\(checkpoint.date.timeIntervalSince1970) \(checkpoint.resolution)"
            )
        }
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
        try change {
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
                INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                VALUES (?, ?, ?, ?, ?, ?, '{"reason":"notRunning"}', ?, ?)
                """,
                SpanRecord.unavailableKind, deviceID, checkpoint.date, date, checkpoint.resolution, ActivityRecorder.logIdentifier, source,
                UUID()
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
            SELECT \(Self.spanColumns) FROM span
            WHERE startDate <= ? AND (endDate IS NULL OR endDate >= ?)
                AND (?3 IS NULL OR kind IN (SELECT value FROM json_each(?3)))
            ORDER BY startDate, id
            """,
            [end, start, kindList], map: Self.spanRecord
        )
    }

    /// The span a UUID names; `nil` when it is not in the library (any more).
    func span(uuid: UUID) throws -> SpanRecord? {
        try database.query("SELECT \(Self.spanColumns) FROM span WHERE uuid = ?", [uuid], map: Self.spanRecord).first
    }

    // MARK: Links

    /// The moment a link stands for, as search gives a moment for what it finds: a moment's
    /// own time; the last frame of a window span, or a span's end (the present while it
    /// holds); the last moment a passage was there; the last moment a window of the app,
    /// site, page or file was in front. `nil` when the library holds nothing it names.
    func date(of link: LibraryLink) throws -> Date? {
        switch link {
        case .moment(let date):
            return date
        case .span(let uuid):
            guard let span = try span(uuid: uuid) else { return nil }
            return try lastFrame(ofWindowSpan: span.id)?.date ?? span.endDate ?? Date()
        case .passage(let hash):
            guard let passage = try passage(hash: hash) else { return nil }
            return passage.lastDate
        case .app(let bundleID):
            // `span_windowApplication` leads straight to the app's latest window in front.
            return try lastFrontWindow("json_extract(value, '$.bundleID') = ? AND json_extract(value, '$.isFront') = 1", bundleID)
        case .site(let host):
            return try lastFrontWindow(
                "\(Self.isFrontWindow) AND instr(lower(json_extract(value, '$.url')), ?) > 0", host
            ) { $0.url.flatMap(SiteRecord.host(of:)) == host }
        case .page(let address):
            return try lastFrontWindow("\(Self.isFrontWindow) AND json_extract(value, '$.url') = ?", address)
        case .file(let path):
            return try lastFrontWindow("\(Self.isFrontWindow) AND json_extract(value, '$.document') = ?", path)
        }
    }

    /// A passage by the hash of its text, with the first and last moments it was there.
    func passage(hash: Data) throws -> PassageRecord? {
        guard let (id, text) = try database.query("SELECT id, text FROM passage WHERE hash = ?", [hash], map: {
            ($0.integer(0), $0.text(1))
        }).first else { return nil }
        let readings = try database.query("SELECT DISTINCT readingID FROM readingPassage WHERE passageID = ?", [id]) { $0.integer(0) }
        let identifiers = Self.jsonArray(readings)
        let frames = try database.query(
            "SELECT MIN(date), MAX(date) FROM frame WHERE readingID IN (SELECT value FROM json_each(?))", [identifiers]
        ) { $0.isNull(0) ? nil : (first: $0.date(0), last: $0.date(1)) }.first ?? nil
        let spans = try database.query(
            """
            SELECT MIN(startDate), MAX(COALESCE(endDate, ?)) FROM span
            WHERE json_extract(value, '$.reading') IN (SELECT value FROM json_each(?))
            """,
            [Date(), identifiers]
        ) { $0.isNull(0) ? nil : (first: $0.date(0), last: $0.date(1)) }.first ?? nil
        let last = try moments(of: readings, bundleIDs: []).values.map(\.date).max()
        let first = [frames?.first, spans?.first].compactMap(\.self).min()
        return PassageRecord(id: id, hash: hash, text: text, firstDate: first, lastDate: last)
    }

    /// The last frame of a window span, when it was in front and recorded.
    private func lastFrame(ofWindowSpan spanID: Int64) throws -> FrameReference? {
        try database.query(
            "SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins) WHERE frame.windowSpanID = ? ORDER BY frame.id DESC LIMIT 1",
            [spanID], map: Self.frameReference
        ).first
    }

    /// The last moment a window in front matched, newest window first: its last frame, or
    /// the frame shown at its end.
    /// - Parameters:
    ///   - condition: What the window spans must meet, in SQL, with one parameter.
    ///   - matches: What the window must also meet, for what SQL can only narrow.
    private func lastFrontWindow(
        _ condition: String, _ value: String, where matches: ((WindowValue) -> Bool)? = nil
    ) throws -> Date? {
        // Without a further test, the newest span that meets the condition is the one.
        let spans = try database.query(
            "SELECT id, endDate, value FROM span WHERE kind = 'window' AND \(condition) ORDER BY startDate DESC LIMIT ?",
            [value, matches == nil ? 1 : -1]
        ) { ($0.integer(0), $0.isNull(1) ? nil : $0.date(1), $0.text(2)) }
        for (id, endDate, value) in spans {
            if let matches {
                guard let window = try? JSONDecoder().decode(WindowValue.self, from: Data(value.utf8)), matches(window) else { continue }
            }
            if let frame = try lastFrame(ofWindowSpan: id) { return frame.date }
            return try frame(at: endDate ?? Date())?.date ?? endDate ?? Date()
        }
        return nil
    }

    private static let spanColumns = "id, kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid"

    private static func spanRecord(_ row: SQLiteRow) -> SpanRecord {
        SpanRecord(
            id: row.integer(0), kind: row.text(1), deviceID: row.integer(2), startDate: row.date(3),
            endDate: row.isNull(4) ? nil : row.date(4), resolution: row.double(5), identifier: row.optionalText(6),
            value: row.text(7), source: row.text(8), uuid: row.uuid(9) ?? UUID()
        )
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

    // MARK: Moments

    /// Everything held about a moment: the frame the timeline shows for it, the spans
    /// that held then, the text of the window in front, and the events and stars from
    /// `reach` before it to `reach` after it.
    func moment(at date: Date, reach: TimeInterval = 30) throws -> MomentRecord {
        var frame: MomentRecord.Frame?
        if let reference = try self.frame(at: date) {
            frame = try database.query(
                """
                SELECT chunk.displayID, chunk.width, chunk.height, frame.textState, frame.readingID
                FROM frame JOIN chunk ON chunk.id = frame.chunkID WHERE frame.id = ?
                """,
                [reference.id]
            ) { row in
                (UInt32(row.integer(0)), Int(row.integer(1)), Int(row.integer(2)),
                 TextState(rawValue: row.integer(3)) ?? .notRead, row.isNull(4) ? nil : row.integer(4))
            }.first.map { display, width, height, textState, readingID in
                MomentRecord.Frame(
                    reference: reference, displayID: display, pixelWidth: width, pixelHeight: height, textState: textState,
                    text: try readingID.flatMap { try Self.reading(id: $0, in: database) }
                )
            }
        }
        let spans = try spans(from: date, to: date).filter { $0.startDate <= date && ($0.endDate ?? .distantFuture) >= date }
        var windowText: MomentRecord.WindowText?
        if let span = spans.last(where: { $0.kind == WindowContentSource.kind }),
           let value = try? JSONDecoder().decode(WindowContentValue.self, from: Data(span.value.utf8)),
           let text = try Self.reading(id: value.reading, in: database) {
            windowText = MomentRecord.WindowText(span: span, text: text, isTruncated: value.isTruncated ?? false)
        }
        let surroundings = DateInterval(start: date.addingTimeInterval(-reach), end: date.addingTimeInterval(reach))
        // A sound still being recorded has no end yet; it holds the moment if it began before.
        let sounds = try database.query(
            "SELECT id, startDate, endDate, textState FROM sound WHERE startDate <= ? AND (endDate IS NULL OR endDate >= ?) ORDER BY startDate",
            [date, date]
        ) { row in
            (id: row.integer(0), start: row.date(1), end: row.isNull(2) ? nil : row.date(2) as Date?,
             state: TextState(rawValue: row.integer(3)) ?? .notRead)
        }.map { sound in
            MomentRecord.Sound(
                id: sound.id, interval: DateInterval(start: sound.start, end: max(sound.start, sound.end ?? date)),
                textState: try speechState(ofSound: sound.id, state: sound.state, at: Int(date.timeIntervalSince(sound.start) * Double(SoundTrack.sampleRate)))
            )
        }
        let speech = try self.spans(from: surroundings.start, to: surroundings.end, kinds: [SpanRecord.speechKind]).compactMap { span in
            guard let value = try? JSONDecoder().decode(SpeechValue.self, from: Data(span.value.utf8)),
                  let text = try Self.reading(id: value.reading, in: database) else { return nil as MomentRecord.Speech? }
            return MomentRecord.Speech(span: span, track: span.identifier.flatMap(SoundTrack.init(rawValue:)), text: text)
        }
        // The site the window in front showed.
        let address = spans.lazy.compactMap { span -> String? in
            guard span.kind == SpanRecord.windowKind,
                  let value = try? JSONDecoder().decode(WindowValue.self, from: Data(span.value.utf8)), value.isFront else { return nil }
            return value.url
        }.first
        let site = try address.flatMap(SiteRecord.host(of:)).flatMap { try self.site(host: $0) }
        return MomentRecord(
            date: date, frame: frame, spans: spans, windowText: windowText, surroundings: surroundings,
            sounds: sounds, speech: speech, site: site,
            events: try events(from: surroundings.start, to: surroundings.end),
            stars: try starDates(from: surroundings.start, to: surroundings.end)
        )
    }

    /// Whether what a sound holds at `position`, in samples from its start, was transcribed:
    /// by the windows of both tracks there, or by the sound's own state where a track has no
    /// window there.
    private func speechState(ofSound soundID: Int64, state: TextState, at position: Int) throws -> TextState {
        guard state != .unreadable else { return .unreadable }
        let tracks = try database.query(
            "SELECT DISTINCT track FROM soundWindow WHERE soundID = ? AND start <= ? AND end > ?", [soundID, position, position]
        ) { $0.text(0) }
        return tracks.count == SoundTrack.allCases.count ? .read : state
    }

    // MARK: Deleting

    /// Deletes every sealed chunk whose frames are all older than `cutoff`, and every
    /// complete sound that ended before it, with their rows.
    func purge(before cutoff: Date) throws {
        let chunks = try database.query(
            """
            SELECT id, relativePath FROM chunk
            WHERE isSealed = 1 AND startDate < ? AND NOT EXISTS (SELECT 1 FROM frame WHERE chunkID = chunk.id AND date >= ?)
            """,
            [cutoff, cutoff]
        ) { ($0.integer(0), $0.text(1)) }
        let sounds = try database.query("SELECT id, relativePath FROM sound WHERE endDate < ?", [cutoff]) { ($0.integer(0), $0.text(1)) }
        try change(commit: .atOnce) {
            for (id, _) in chunks {
                try database.run("DELETE FROM frame WHERE chunkID = ?", id)
                try database.run("DELETE FROM chunk WHERE id = ?", id)
            }
            for (id, _) in sounds {
                try database.run("DELETE FROM sound WHERE id = ?", id)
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
        try reconcilePictureVectors()
        try giveBackFreePages()
        for (_, relativePath) in sounds {
            try? FileManager.default.removeItem(at: location.soundURL(relativePath: relativePath))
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
        try database.run(
            """
            DELETE FROM reading WHERE id NOT IN (SELECT readingID FROM frame WHERE readingID IS NOT NULL)
                AND id NOT IN (
                    SELECT json_extract(value, '$.reading') FROM span WHERE json_extract(value, '$.reading') IS NOT NULL
                )
            """
        )
        try deleteUnusedPassages()
        try database.execute("DELETE FROM picture WHERE id NOT IN (SELECT pictureID FROM framePicture)")
        try database.run(
            """
            DELETE FROM application
            WHERE bundleID NOT IN (SELECT json_extract(value, '$.bundleID') FROM span WHERE kind = 'window')
            """
        )
    }

    /// Removes rows left without frames after interrupted chunks were trimmed at launch.
    func cleanUpAfterRecovery() throws {
        try change(commit: .atOnce) { try deleteOrphanedRows() }
        try reconcilePictureVectors()
        try giveBackFreePages()
    }

    /// Deletes all recordings. Capture of the screen and of sound and the activity log must
    /// be stopped first.
    func deleteAll() throws {
        try change(commit: .atOnce) {
            try database.execute("DELETE FROM property WHERE name = 'activityCheckpoint'")
            for table in ["frame", "reading", "passage", "picture", "chunk", "sound", "application", "site", "span", "event", "star"] {
                try database.execute("DELETE FROM \(table)")
            }
        }
        passageRemovalCount += 1
        try reconcilePictureVectors()
        // No picture model is in use, so no store is open: the files go as they are.
        if pictureVectors == nil { try? FileManager.default.removeItem(at: location.pictureVectorsDirectory) }
        // Writes the file anew, so that nothing of what was deleted stays in its free pages.
        try database.execute("VACUUM")
        try database.checkpoint()
        try? FileManager.default.removeItem(at: location.chunksDirectory)
        try? FileManager.default.removeItem(at: location.soundsDirectory)
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
    }
}
