import CryptoKit
import CWordIndex
import Foundation
import OSLog
import SQLite3
import Synchronization
import zlib

/// The on-disk record of everything captured: chunks of video, the frames inside them,
/// their searchable text, and the activity log.
///
/// The capture pipeline is the only writer. It allocates identifiers itself (seeded from
/// `identifierSeeds()`), so rows can be written in order without waiting for the database.
actor Library {
    nonisolated let location: LibraryLocation
    nonisolated let importRevision = ImportRevision()
    /// Changes when an answer given to an agent may hold what may not be given any more.
    nonisolated let answerRevision = AnswerRevision()
    private let database: SQLiteDatabase
    /// The values that are kept in blocks: the passages' text and the readings' layouts.
    private let blocks: ValueBlocks
    /// What an agent's queries read while apps are excluded.
    private let permittedRows: PermittedRows
    /// How passages, readings and pictures are found by their hashes.
    private let hashes: Hashes
    /// How the readings that show an entry are found.
    private let entryUses: EntryUseIndex
    /// The readings in scope and when they were last shown, for the statements that need them.
    private let readingScope = ReadingScope()
    /// The most recent period filter. Keep the frame bits too, so a late reading or
    /// picture can invalidate the filter without looking up the frame's date.
    private var periodFilter: (period: DateInterval, frames: IdentifierSet, scope: SearchScope)?
    /// The text an agent's searches of the whole library are kept to.
    private var permittedText: PermittedText?

    private final class ReadingScope: @unchecked Sendable {
        var readings = IdentifierSet()
        var lastShown = Recency()
    }

    /// The indexes of the rows that the library keeps once, by their hashes.
    private struct Hashes {
        let passages: HashIndex
        let readings: HashIndex
        let pictures: HashIndex

        init(database: SQLiteDatabase) {
            passages = HashIndex(table: "passage", database: database)
            readings = HashIndex(table: "reading", database: database)
            pictures = HashIndex(table: "picture", database: database)
        }

        var all: [HashIndex] { [passages, readings, pictures] }
    }
    /// The library's hold on its folder, until it is closed.
    private let lock: LibraryLock
    private let wordIndex: WordIndex
    private let indexAfterDeletion: @Sendable (Library, WordIndexRewrites) async throws -> Void
    /// The other identifiers of the apps whose recordings are deleted.
    private let counterparts: AppCounterparts
    /// How many times entries were deleted since the library was opened, by which the
    /// indexes of entries tell that they hold entries that are gone.
    private var entryRemovalCount = 0
    /// Between readings of vector progress, ordinary text replacements need
    /// only the affected entries checked. An unbounded deletion drops the hint.
    private var progressChanges: (since: Int, entries: Set<Int64>)?
    /// Possible orphans only. Recheck references at commit in case the same text
    /// was used again, an edit rolled back, or a recording was removed meanwhile.
    private var replacedReadings = Set<Int64>()
    /// After a failure let the reader or background indexing retry, without accumulating IDs
    /// or trying the same failing deletion on each recording commit.
    private var needsTextRecovery = false
    /// The words of readings that searches placed results by lately (`picturesShowing`).
    private var readingWords = ReadingWords()
    private let logger = Logger(subsystem: "Library", category: "Library")
    /// How long after its first change a transaction of gathered changes is committed; `nil`
    /// to leave every commit to the caller of `commit()`.
    private let commitInterval: Duration?
    private var commitTask: Task<Void, Never>?
    /// A transaction of gathered changes. What wrote in it learns here whether that was
    /// committed, also when a different writer committed it or made SQLite undo it.
    nonisolated final class ActivityCommit: Sendable {
        enum Outcome { case gathering, committed, rolledBack }
        private struct State {
            var outcome = Outcome.gathering
            var loss: (any Error)?
            var observers: [@Sendable ((any Error)?) -> Void] = []
        }
        private let state = Mutex(State())
        var outcome: Outcome { state.withLock { $0.outcome } }

        /// Has `observer` told once how the transaction ends: with the error that undid it,
        /// or with `nil` once it is committed.
        func whenEnded(_ observer: @escaping @Sendable ((any Error)?) -> Void) {
            let (isEnded, loss) = state.withLock { state in
                if state.outcome == .gathering { state.observers.append(observer) }
                return (state.outcome != .gathering, state.loss)
            }
            if isEnded { observer(loss) }
        }

        fileprivate func end(undoneBy loss: (any Error)? = nil) {
            let observers = state.withLock { state in
                defer { state = State(outcome: loss == nil ? .committed : .rolledBack, loss: loss) }
                return state.observers
            }
            for observer in observers { observer(loss) }
        }
    }

    /// The changes gathered so far, while there are any.
    private var gathered: ActivityCommit?
    /// Whether a change is being made. The changes it is made of belong to it.
    private var isChanging = false
    /// The vectors of the pictures, once `preparePictures` said which files and code make them.
    private var pictureVectors: VectorStore?
    /// The files of vectors do not undo with the database. A vector whose picture was undone
    /// would take a place among the nearest, so a search removes those first
    /// (`pictureVectorsInUse`).
    private enum VectorsWithoutPicture { case none, whenUndone, some }
    private var vectorsWithoutPicture = VectorsWithoutPicture.none
    /// Pictures that no frame shows since theirs was looked at again: those of the transaction under way, whose vectors
    /// are needed when it is undone, and those committed, whose vectors are removed many at a time. No search gives them.
    private var replacedPictures = (uncommitted: Set<Int64>(), committed: Set<Int64>())
    /// How many times a frame got its pictures since the library was opened, and the frames that did last, the latest last.
    private var framesGivenPictures = (count: 0, last: [Int64]())
    /// Far more than get theirs while a search runs.
    private static let framesGivenPicturesKept = 1000
    /// Removing vectors brings the files to the disk, which stops the library for tens of milliseconds.
    private static let replacedPicturesRemovedTogether = 1000
    /// The last number given to a picture. SQLite counts in a table, which is undone with the
    /// pictures: then it would give a number to a second picture while a search still holds it
    /// for the first, or the first's vector is still in the files.
    private var lastPictureID: Int64?
    /// Replacements are written before any row names them. A deferred sweep
    /// can run while the actor waits for the writer.
    private var filesBeingWritten: Set<String> = []
    /// Every chunk that is not sealed is here, waiting or set aside, or is being written.
    nonisolated let waitingChunks = Mutex(WaitingChunks())
    /// The sealed chunks that could not be decoded for the indexers, which share it.
    nonisolated let chunkDecoding = Mutex(ChunkDecodingFailures())
    /// The attempt to seal them that is under way.
    private var sealing: Task<Void, Never>?
    /// How long a finished movie or sound that could not be stored as such is not tried again.
    nonisolated let retryInterval: Duration
    /// When the last commit of changes succeeded, by which the disk is known to work.
    private(set) var lastSaved: ContinuousClock.Instant?
    /// The sounds of earlier runs that could not be ended at launch. The recorder takes them
    /// and tries again.
    private var soundsLeftUnended: [SoundLeftUnended] = []
    /// The launch before which the sounds left unended could not be read (`takeSoundsLeftUnended`).
    private var unreadSoundsBegunBefore: Date?
    /// The request of the user's whose turns run: a file listed to remove meanwhile is its.
    private var runningDeletion: Int64?
    /// Whether files were listed to remove since the log of writes was last put on the disk
    /// (`makeRemovalsDurable()`). A change undone leaves it set: one more flush does no harm.
    private var removalsNoted = false
    /// The files listed to remove since a step last tried them (`removeJustListed()`).
    private var justListed: [String] = []
    /// Whether states that an earlier run of the app left open wait for the activity log to
    /// end them (`resumeActivity`): until then a use of a microphone left open takes in all
    /// later sound.
    private var spansLeftOpen = false

    /// The problems of requests, as `deletion.problem` keeps them, that could not be stored
    /// with their requests: the one place besides the rows that alerts read.
    private var unstoredProblems: [Int64: String] = [:]
    /// Whether the deletions stop after the turn under way (`endDeletions()`).
    private var deletionsEnded = false
    private var isEnding: Bool { isClosed || deletionsEnded }
    struct LibraryClosedError: LocalizedError {
        var errorDescription: String? { "The library was closed." }
    }

    /// Whether `close()` was called: work that was under way must not commit after it.
    private var isClosed = false

    /// The longest that a change waits for its commit: what the app loses of the last
    /// seconds when it stops without notice. Chromium's history database commits at the
    /// same interval.
    static let standardCommitInterval: Duration = .seconds(10)
    /// How long after finished chunks could not be sealed, or sounds ended, they are tried again
    /// at the earliest.
    static let standardRetryInterval: Duration = .seconds(10)
    /// The log of writes is moved into the database file once it holds this many pages:
    /// SQLite's own default.
    private static let checkpointPageCount = 1_000

    /// Launch waits for migrations, the recording folder walk and the repair
    /// of interrupted files before any recorder can start. Resolve the paths
    /// and device on the same queue as the blocking work of opening SQLite.
    @concurrent static func open(
        at location: @Sendable () -> LibraryLocation, device: @Sendable () -> DeviceIdentity
    ) async throws -> Library {
        let executor = QueueTaskExecutor(label: "Library.open")
        return try await withTaskExecutorPreference(executor) {
            let library = try Library(location: location(), device: device())
            // Those left open by a crash or a forced quit keep the frames that reached the disk.
            await library.sealFinishedChunks()
            await SoundRecorder.endInterruptedSounds(in: library)
            return library
        }
    }

    static func defineReportedIdentifier(in database: SQLiteDatabase) throws {
        try database.define(function: "reportedIdentifier", argumentCount: 1) { call in
            call.answer(ExcludedApps.reportedIdentifier(call.text(0)))
        }
    }

    /// - Parameter device: The Mac the library is on, for rows a migration writes.
    /// - Parameter commitInterval: How long a change waits for its commit; `nil` to leave every
    ///   commit to the caller of `commit()`.
    /// - Parameter retryInterval: How long a chunk that could not be sealed, or a sound that
    ///   could not be ended, is not tried again.
    /// - Parameter counterparts: The other identifiers of the apps whose recordings are deleted.
    init(
        location: LibraryLocation, device: DeviceIdentity = .current, commitInterval: Duration? = Library.standardCommitInterval,
        retryInterval: Duration = Library.standardRetryInterval, counterparts: AppCounterparts = .shared,
        indexAfterDeletion: @escaping @Sendable (Library, WordIndexRewrites) async throws -> Void = { try await $0.removeDeletedWords(rewriting: $1) },
        duringWordIndexMerge: (@Sendable (_ isHeld: Bool) async -> Void)? = nil
    ) throws {
        self.indexAfterDeletion = indexAfterDeletion
        self.counterparts = counterparts
        self.location = location
        self.commitInterval = commitInterval
        self.retryInterval = retryInterval
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        lock = try LibraryLock(directory: location.directory)
        // Hold the same lock across both connections so no other build can
        // migrate the library between the check and the first write.
        database = try SQLiteDatabase.open(at: location.databaseURL) { database in
            _ = try Self.appliedMigrations(in: database)
        }
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        // Rows deleted leave their pages free in the file. In incremental mode the file keeps
        // what it needs to give them back (`giveBackFreePages`); a new file takes the mode here,
        // before its first table, and a file made without it takes it by one VACUUM below.
        try database.execute("PRAGMA auto_vacuum = INCREMENTAL")
        // The log of writes keeps the size it reached until it is cut: a VACUUM or a large
        // deletion would leave it as large as the pages it wrote. 512 KB is Android's default.
        // Deleted rows are written over with zeros, so that what is deleted is not left in
        // the file's free space.
        // A change that is undone alone (`change`) needs the pages as they were before it.
        // SQLite keeps them in a temporary file unless told to keep them in memory, and in a
        // file they were a third of all the bytes the library wrote.
        try database.execute(
            """
            PRAGMA journal_mode = WAL; PRAGMA journal_size_limit = 524288; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;
            PRAGMA temp_store = MEMORY;
            PRAGMA secure_delete = ON;
            """
        )
        try Self.migrate(database, at: location, device: device)
        if try database.query("PRAGMA auto_vacuum", map: { $0.integer(0) }) != [2] {
            try database.execute("VACUUM")
        }
        blocks = try ValueBlocks(database: database, columns: [.passageText, .readingLayout])
        try database.define(function: WindowCondition.hostFunction, argumentCount: 1) { call in
            call.answer(call.text(0).flatMap(SiteRecord.host(of:)))
        }
        try Self.defineReportedIdentifier(in: database)
        try Self.defineSoundUseOfApps(in: database)
        try SearchStretches.defineFunctions(in: database)
        let permittedRows = try PermittedRows(database: database, revision: answerRevision)
        self.permittedRows = permittedRows
        database.statement = { [unowned permittedRows] in try permittedRows.statement(for: $0) }
        hashes = Hashes(database: database)
        entryUses = try EntryUseIndex(database: database)
        try database.define(function: "readingIsInScope", argumentCount: 1) { [readingScope] call in
            call.answer(readingScope.readings.contains(call.integer(0)) ? 1 : 0)
        }
        try database.define(function: "readingRecency", argumentCount: 1) { [readingScope] call in
            let key = readingScope.lastShown[call.integer(0)]
            // SQLite compares blobs byte by byte. Both parts of the key are unsigned.
            withUnsafeBytes(of: (key.number.bigEndian, key.row.bigEndian)) { call.answer(blob: $0) }
        }
        wordIndex = WordIndex(directory: location.wordIndexDirectory, duringMerge: duringWordIndexMerge)
        // Only a file that the library itself listed to remove (`fileToRemove`) is ever removed.
        // A movie or sound that no row names and no list holds is kept where it is: a database
        // put back from a backup without its movies and sounds names fewer files than the
        // folders hold, and those files are the only copies of what was recorded after the
        // backup. Empty folders go, while nothing writes in the folders yet.
        do {
            let named = Set(try Self.namedFiles(in: database, at: location).map { $0.lowercased() })
            let unnamed = RecordingFileRemoval(location: location).unnamedFiles(named: named, prune: true).files
            if !unnamed.isEmpty { logger.notice("Kept \(unnamed.count) movies and sounds that no row names") }
        } catch {
            logger.error("Could not look for the files that no row names: \(String(describing: error))")
        }
        spansLeftOpen = try !database.query(
            "SELECT 1 FROM span INDEXED BY span_open WHERE endDate IS NULL AND NOT \(Self.importedSource) LIMIT 1", map: { _ in true }
        ).isEmpty
        // A migration may have deleted much, and the app may have ended before a deletion
        // had emptied the log.
        try Self.giveBackFreePages(of: database)
        if try !database.checkpoint(.truncate) { logger.notice("The log of writes is being read and was not emptied at open") }
        let unsealed = try database.query("SELECT id, startDate, relativePath FROM chunk WHERE isSealed = 0") {
            ($0.integer(0), WaitingChunks.Chunk(startDate: $0.date(1), relativePath: $0.text(2), isFromEarlierRun: true))
        }
        waitingChunks.withLock { $0.chunks = Dictionary(uniqueKeysWithValues: unsealed) }
        // Only the library's own isolation uses the connection.
        database.whenUndone = { [weak self] error in self?.assumeIsolated { $0.changesWereUndone(by: error) } }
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
        case brokenReferences(migration: String)
        /// The library was migrated by a newer build, or by a build of other changes: it has
        /// had entries of `migrations` that this build does not have, or in another order.
        case unknownMigrations([String])

        var errorDescription: String? {
            switch self {
            case .brokenReferences(let name): "The migration \(name) left rows referring to rows that are gone."
            case .unknownMigrations(let names): "The library has had migrations this build does not have, or in another order: \(names.joined(separator: ", "))."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .brokenReferences: nil
            case .unknownMigrations: String(localized: "The library is from a newer version of \(LocalizedText.appName). Install the latest version of \(LocalizedText.appName) to open it.", comment: "Under the alert that the app can’t open its library, when a newer version of the app made it. Both placeholders are the app’s name. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
            }
        }
    }

    /// The schema version this build makes. The library keeps the names of the entries of
    /// `migrations` it has had (`migration`), and `PRAGMA user_version` counts them, which is
    /// what builds from before the names were kept read to refuse a library they do not know.
    static var schemaVersion: Int { migrations.count }

    /// One change to the library's schema and stored data, known by its name, which never
    /// changes: the library keeps the names of the entries it has had, so that a build tells
    /// a library migrated by another build's entries from its own. The entries run in the
    /// order of `migrations`, as the established migrators of SQLite apps run theirs
    /// (GRDB's `DatabaseMigrator`).
    private struct Migration {
        let name: String
        let sql: String
        /// Whether the entry makes a table again that other tables refer to. SQLite can only
        /// do that with foreign keys off; they are checked before the entry is kept.
        let rebuildsTables: Bool
        /// Work on the stored data that SQL alone cannot do, after the SQL.
        let dataMove: (@Sendable (SQLiteDatabase, LibraryLocation) throws -> Void)?

        init(_ name: String, sql: String, rebuildsTables: Bool = false, then dataMove: (@Sendable (SQLiteDatabase, LibraryLocation) throws -> Void)? = nil) {
            self.name = name
            self.sql = sql
            self.rebuildsTables = rebuildsTables
            self.dataMove = dataMove
        }
    }

    // MARK: Schema

    private static let migrations: [Migration] = [
        Migration("recordings", sql: """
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
        """),
        // Text of the frontmost window, other text and the window title are indexed apart
        // so search can weigh them.
        Migration("textFieldsApart", sql: """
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
        """),
        // A star marks a moment in time, not a frame; the frame is looked up from the time.
        Migration("starsByTime", sql: """
        CREATE TABLE star (date REAL PRIMARY KEY) WITHOUT ROWID;
        INSERT OR IGNORE INTO star SELECT date FROM frame WHERE isStarred = 1;
        DROP INDEX frame_isStarred;
        ALTER TABLE frame DROP COLUMN isStarred;
        """),
        // How each recorded app looked when it was last seen installed, for showing its
        // recordings after the app itself is gone.
        Migration("applicationLooks", sql: """
        CREATE TABLE application (
            bundleID TEXT PRIMARY KEY,
            icon BLOB NOT NULL,
            red REAL NOT NULL,
            green REAL NOT NULL,
            blue REAL NOT NULL
        );
        """),
        // Vectors that stand for the meaning of a screen's text, a few per distinct content,
        // and which model made them. They go when their content goes.
        Migration("textVectors", sql: """
        CREATE TABLE embedding (
            id INTEGER PRIMARY KEY,
            contentID INTEGER NOT NULL REFERENCES content(id) ON DELETE CASCADE,
            vector BLOB NOT NULL
        );
        CREATE INDEX embedding_contentID ON embedding(contentID);
        CREATE TABLE property (name TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
        """),
        // The activity log: states that held over a stretch of time (spans) and things that
        // happened at one moment (events), each with the device it was recorded on. A value
        // is stored as it was at the time, beside the system's identifier where there is one.
        Migration("activityLog", sql: """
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
        """),
        // Which window was in front is a window span like any other window's, not a table
        // of its own. Each segment becomes the span of its window, and frames point to it.
        // `temp.thisDevice` is filled in by `migrate`.
        Migration("frontWindowSpans", sql: """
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
        """),
        // Text has one store whatever it came from; each row says where it came from.
        Migration("textSource", sql: """
        ALTER TABLE content ADD COLUMN source TEXT NOT NULL DEFAULT 'recognition';
        """),
        // Whether a frame's text was read, so that "no text" does not also mean "not read yet".
        Migration("frameTextState", sql: """
        ALTER TABLE frame ADD COLUMN textState INTEGER NOT NULL DEFAULT 0;
        UPDATE frame SET textState = 1 WHERE contentID IS NOT NULL;
        CREATE INDEX frame_notRead ON frame(id) WHERE textState = 0;
        """),
        // Pixels per point of the display, so a frame can be shown at the size it had.
        // Empty for chunks recorded before this was stored.
        Migration("chunkScale", sql: """
        ALTER TABLE chunk ADD COLUMN scale REAL;
        """),
        // Text kept once however often it appears, named by the records that show it.
        Migration("textBlocks", sql: """
        CREATE TABLE block (
            id INTEGER PRIMARY KEY,
            hash BLOB NOT NULL UNIQUE,
            text TEXT NOT NULL
        );
        """),
        // One store for all text. A passage is a piece of text kept once, with a word index;
        // a reading is the text one source gave at one moment, as passages in order. The
        // text kept until now is moved over by `moveTextToReadings` before the next entry.
        Migration("passagesAndReadings", sql: """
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
        """, then: { database, _ in try moveTextToReadings(database) }),
        // Frames name their reading. The earlier stores of text go, and so do the vectors
        // made from them: a vector now belongs to a passage.
        Migration("framesNameReadings", sql: """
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
        """),
        // A window span names a reading too: the window's description.
        Migration("windowDescriptions", sql: """
        DROP INDEX span_reading;
        CREATE INDEX span_reading ON span(json_extract(value, '$.reading'));
        """, then: { database, _ in try moveTitlesToWindowDescriptions(database) }),
        // The words of the passages are indexed outside the database (`WordIndex`), which
        // tells passages apart by identifier alone: an identifier is never given twice.
        Migration("wordIndexOutside", sql: """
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
        """, rebuildsTables: true),
        // Pictures: each kept once with its vector, and where each frame shows it. An
        // identifier is never given twice, so vectors can be loaded from the last one seen.
        Migration("pictures", sql: """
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
        """),
        // The vectors of passages are kept in files of their own (`VectorStore`), where a
        // search reads them without loading them, under their provenance. Nothing records
        // which files made the vectors here, so they go and are made again.
        Migration("passageVectorFiles", sql: """
        DROP TABLE embedding;
        DELETE FROM property WHERE name = 'embeddingModel';
        """),
        // Windows by app, then whether in front, then start: finding an app's windows, the
        // latest window of each app in front (`applications`) and every app recorded are
        // walks of this one index, not scans of every window.
        Migration("windowsByApplication", sql: """
        DROP INDEX span_windowBundleID;
        CREATE INDEX span_windowApplication
            ON span(json_extract(value, '$.bundleID'), json_extract(value, '$.isFront'), startDate) WHERE kind = 'window';
        """),
        // Sound: one file for each stretch in which the Mac played or heard something, with
        // a track for each source. What was said is a span of the activity log that names
        // a reading, like any other text.
        Migration("sounds", sql: """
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
        """),
        // The web sites seen in windows, by host, with the icon each gives for itself.
        Migration("sites", sql: """
        CREATE TABLE site (
            host TEXT PRIMARY KEY,
            icon BLOB,
            checkedDate REAL NOT NULL
        ) WITHOUT ROWID;
        """),
        // A frame is given up on only once reading it from its chunk failed too. The frames
        // given up on before, many of them only because Vision was not ready yet, get that
        // reading.
        Migration("framesGivenUpReadAgain", sql: "UPDATE frame SET textState = 0 WHERE textState = 2;"),
        // Frames whose reading did not finish wait with those nobody has tried, behind them.
        Migration("unfinishedFramesWait", sql: """
        DROP INDEX frame_notRead;
        CREATE INDEX frame_awaitingText ON frame(textState, id) WHERE textState IN (0, 3);
        """),
        // A key press names its key as the system's menus do: the arrows, delete keys, page
        // and line keys and F1 to F20 were stored as the characters AppKit gives them, which
        // no font draws, and a space as a space.
        Migration("keyNames", sql: """
        UPDATE event SET value = json_set(value, '$.keys', replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(json_extract(value, '$.keys'), char(63232), '↑'), char(63233), '↓'), char(63234), '←'), char(63235), '→'), char(63236), 'F1'), char(63237), 'F2'), char(63238), 'F3'), char(63239), 'F4'), char(63240), 'F5'), char(63241), 'F6'), char(63242), 'F7'), char(63243), 'F8'), char(63244), 'F9'), char(63245), 'F10'), char(63246), 'F11'), char(63247), 'F12'), char(63248), 'F13'), char(63249), 'F14'), char(63250), 'F15'), char(63251), 'F16'), char(63252), 'F17'), char(63253), 'F18'), char(63254), 'F19'), char(63255), 'F20'), char(63272), '⌦'), char(63273), '↖'), char(63275), '↘'), char(63276), '⇞'), char(63277), '⇟'), char(63289), '⌧'), char(127), '⌫'))
        WHERE kind = 'keyPress';
        UPDATE event SET value = json_set(value, '$.keys', substr(json_extract(value, '$.keys'), 1, length(json_extract(value, '$.keys')) - 1) || '␣')
        WHERE kind = 'keyPress' AND substr(json_extract(value, '$.keys'), -1) = ' ';
        """, then: { database, _ in try nameModifiersByIdentifier(database) }),
        // Pictures are kept under their provenance, the files and the code that made them.
        // Nothing records which code made the pictures here, so they are made again.
        Migration("pictureProvenance", sql: "DELETE FROM property WHERE name = 'pictureModel';"),
        // A span is named outside the app by a UUID of its own, which no change to the
        // library's rows changes (`LibraryLink`). `nameSpansByUUID` gives one to every span.
        Migration("spanUUIDs", sql: """
        ALTER TABLE span ADD COLUMN uuid BLOB;
        CREATE UNIQUE INDEX span_uuid ON span(uuid);
        """, then: { database, _ in try nameSpansByUUID(database) }),
        // Speech is kept under its provenance, the files and the code that wrote it down.
        // Nothing records which files wrote the speech here, so its value keeps the model's
        // identifier, and its sounds are transcribed again (`prepareSpeech`). A sound is
        // transcribed one window at a time, while it is still being recorded, and each window
        // of a track transcribed is a row: where a sound has been transcribed to.
        Migration("speechProvenance", sql: """
        UPDATE span SET value = json_remove(json_set(value, '$.provenance', json_extract(value, '$.model')), '$.model')
        WHERE kind = 'speech';
        CREATE TABLE soundWindow (
            soundID INTEGER NOT NULL REFERENCES sound(id) ON DELETE CASCADE,
            track TEXT NOT NULL,
            start INTEGER NOT NULL,
            end INTEGER NOT NULL,
            PRIMARY KEY (soundID, track, start)
        ) WITHOUT ROWID;
        """),
        // The text of the windows of some apps in a period, which a search kept to those
        // apps looks up, as it does their windows (`span_windowApplication`).
        Migration("windowTextByApplication", sql: """
        CREATE INDEX span_windowContentApplication
            ON span(json_extract(value, '$.bundleID'), startDate) WHERE kind = 'windowContent';
        """),
        // The vectors of pictures are kept as the vectors of passages are, in files of their
        // own (`VectorStore`), where a search reads them without loading them; a picture's
        // row keeps its hash, by which a frame that shows it again finds it. Each kind of
        // vector has its folder (`moveVectorsToFoldersByKind`).
        Migration("pictureVectorFiles", sql: "", rebuildsTables: true, then: moveVectorsToFoldersByKind),
        // What search ranks is an entry: a passage in the document it was read in, or a
        // document's description by itself. A reading is the text one source gave in one
        // document: it names the description of the window it was read in, and each of its
        // passages names its entry, so that an entry leads to the readings that show it and
        // a reading to its entries without a look-up of the pair. An identifier is never
        // given twice: the indexes of entries tell them apart by it alone. The text kept
        // until now is given its documents and entries by `placeReadingsInDocuments`.
        Migration("entries", sql: """
        CREATE TABLE entry (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            passageID INTEGER REFERENCES passage(id) ON DELETE CASCADE,
            descriptionID INTEGER REFERENCES reading(id) ON DELETE CASCADE,
            CHECK (passageID IS NOT NULL OR descriptionID IS NOT NULL)
        );
        CREATE UNIQUE INDEX entry_passage ON entry(passageID, COALESCE(descriptionID, 0)) WHERE passageID IS NOT NULL;
        CREATE UNIQUE INDEX entry_descriptionAlone ON entry(descriptionID) WHERE passageID IS NULL;
        CREATE INDEX entry_descriptionID ON entry(descriptionID) WHERE descriptionID IS NOT NULL;
        ALTER TABLE reading ADD COLUMN descriptionID INTEGER REFERENCES reading(id);
        CREATE INDEX reading_descriptionID ON reading(descriptionID) WHERE descriptionID IS NOT NULL;
        ALTER TABLE readingPassage ADD COLUMN entryID INTEGER REFERENCES entry(id);
        CREATE INDEX readingPassage_entryID ON readingPassage(entryID) WHERE entryID IS NOT NULL;
        """, then: placeReadingsInDocuments),
        // The values of neighbouring rows are nearly the same bytes, and are kept together:
        // a passage's text and a reading's layout are in a table of the new values, and are
        // then packed with their neighbours' into a block (`ValueBlocks`). A block holds the
        // values of the rows from its first row to the next block's first.
        // `keepValuesInBlocks` makes the tables, packs what is stored and makes `passage`
        // and `reading` again without the values.
        //
        // A use of a passage names its entry, which names the passage, so the uses of a
        // passage are found through its entries. Only the parts of a window's description
        // have no entry, and the index of uses by passage holds only those: the index of all
        // of them took a place for every passage of every reading stored. The table is made
        // again without the constraint on its passage, which needed that index to look for
        // a deleted passage's uses; a passage goes only when no entry and no description
        // holds it (`deleteOrphanedRows`).
        Migration("valueBlocks", sql: """
        CREATE TABLE readingPassageNew (
            readingID INTEGER NOT NULL REFERENCES reading(id) ON DELETE CASCADE,
            position INTEGER NOT NULL,
            passageID INTEGER NOT NULL,
            part INTEGER NOT NULL,
            entryID INTEGER REFERENCES entry(id),
            PRIMARY KEY (readingID, position)
        ) WITHOUT ROWID;
        INSERT INTO readingPassageNew (readingID, position, passageID, part, entryID)
        SELECT readingID, position, passageID, part, entryID FROM readingPassage ORDER BY readingID, position;
        DROP TABLE readingPassage;
        ALTER TABLE readingPassageNew RENAME TO readingPassage;
        CREATE INDEX readingPassage_entryID ON readingPassage(entryID) WHERE entryID IS NOT NULL;
        CREATE INDEX readingPassage_passageWithoutEntry ON readingPassage(passageID) WHERE entryID IS NULL;
        """, rebuildsTables: true, then: { database, _ in try keepValuesInBlocks(database) }),
        // Rows that the system reported of the user's devices, read from its own store. A
        // device is known by the identifier of its hardware (a Mac the app recorded on) or by
        // the identifier the system's messaging gives it; each identifier the system's sync
        // gave it is an alias (`deviceAlias`), with what the sync said of the device then.
        // `importSegment` holds how many records of each file of the store were read, by the
        // folder the file is in, which is where the records came from and not which device
        // they are of, and `importOrigin` which record each row came from; a row that several
        // devices reported has an origin for each. `deletedPeriod` holds the stretches the
        // user deleted, of which nothing reported later is stored. Each kind of state that is
        // read has indexes of its spans by device, by start and by end, which is how the
        // states that a new record ends are found.
        Migration("reportedDevices", sql: """
        CREATE TABLE deviceNew (
            id INTEGER PRIMARY KEY,
            identifier TEXT UNIQUE,
            messagingIdentifier TEXT UNIQUE,
            model TEXT,
            label TEXT
        );
        INSERT INTO deviceNew (id, identifier, model) SELECT id, identifier, model FROM device;
        DROP TABLE device;
        ALTER TABLE deviceNew RENAME TO device;
        CREATE TABLE deviceAlias (
            syncIdentifier TEXT PRIMARY KEY,
            deviceID INTEGER NOT NULL REFERENCES device(id),
            platform TEXT,
            systemBuild TEXT,
            lastSyncDate REAL
        ) WITHOUT ROWID;
        CREATE INDEX deviceAlias_deviceID ON deviceAlias(deviceID);
        CREATE TABLE importSegment (
            id INTEGER PRIMARY KEY,
            source TEXT NOT NULL,
            folder TEXT NOT NULL,
            name TEXT NOT NULL,
            deviceID INTEGER NOT NULL REFERENCES device(id),
            recordCount INTEGER NOT NULL,
            UNIQUE (source, folder, name)
        );
        CREATE TABLE importOrigin (
            segmentID INTEGER NOT NULL REFERENCES importSegment(id) ON DELETE CASCADE,
            offset INTEGER NOT NULL,
            length INTEGER NOT NULL,
            spanID INTEGER REFERENCES span(id) ON DELETE CASCADE,
            eventID INTEGER REFERENCES event(id) ON DELETE CASCADE,
            PRIMARY KEY (segmentID, offset)
        ) WITHOUT ROWID;
        CREATE INDEX importOrigin_spanID ON importOrigin(spanID) WHERE spanID IS NOT NULL;
        CREATE INDEX importOrigin_eventID ON importOrigin(eventID) WHERE eventID IS NOT NULL;
        CREATE TABLE deletedPeriod (startDate REAL NOT NULL, endDate REAL NOT NULL);
        CREATE INDEX span_appFocus ON span(deviceID, startDate) WHERE kind = 'appFocus';
        CREATE INDEX span_appFocusEnd ON span(deviceID, endDate) WHERE kind = 'appFocus';
        CREATE INDEX span_nowPlaying ON span(deviceID, startDate) WHERE kind = 'nowPlaying';
        CREATE INDEX span_nowPlayingEnd ON span(deviceID, endDate) WHERE kind = 'nowPlaying';
        CREATE INDEX span_focus ON span(deviceID, startDate) WHERE kind = 'focus';
        CREATE INDEX span_focusEnd ON span(deviceID, endDate) WHERE kind = 'focus';
        CREATE INDEX span_interaction ON span(identifier) WHERE kind = 'interaction';
        CREATE INDEX event_interaction ON event(identifier) WHERE kind = 'interaction';
        """, rebuildsTables: true),
        // Nothing the system reported of this Mac is kept for a time the user paused
        // recording on it. The log's own stretches of not being written are found by device
        // and start. `cutImportedWhilePaused` takes out what was stored before this version.
        Migration("importedLeftOutWhilePaused", sql: """
        CREATE INDEX span_logUnavailable ON span(deviceID, startDate) WHERE kind = 'unavailable' AND identifier = 'activity';
        """, then: { database, _ in try cutImportedWhilePaused(database) }),
        // The people each interaction was with, by the handle the system gave for them, so
        // that a person's interactions are found without reading every interaction's value:
        // the sender of a message, the recipients of one sent, the other side of a call. The
        // recipients of a message received are not among them: they hold the user's own
        // handle, which the system does not mark. A handle that is not a phone number or an
        // address is an app's own identifier and holds only in that app (`app`, its bundle
        // identifier in lower case, as the case of the system's names varies). `contact` is
        // the system's identifier of the contact the handle belongs to, where the role has
        // one handle and one contact, so that the two are known to go together. The rows
        // are made by triggers from the value of each interaction stored, so that every way
        // in (the import, a span cut in pieces) keeps them, and go with it.
        Migration("interactionHandles", sql: """
        CREATE TABLE interactionHandle (
            spanID INTEGER REFERENCES span(id) ON DELETE CASCADE,
            eventID INTEGER REFERENCES event(id) ON DELETE CASCADE,
            handle TEXT NOT NULL,
            app TEXT,
            contact TEXT,
            name TEXT
        );
        CREATE INDEX interactionHandle_handle ON interactionHandle(handle, app);
        CREATE INDEX interactionHandle_contact ON interactionHandle(contact) WHERE contact IS NOT NULL;
        CREATE INDEX interactionHandle_spanID ON interactionHandle(spanID) WHERE spanID IS NOT NULL;
        CREATE INDEX interactionHandle_eventID ON interactionHandle(eventID) WHERE eventID IS NOT NULL;
        CREATE TRIGGER span_interactionHandle AFTER INSERT ON span WHEN NEW.kind = 'interaction' BEGIN
            INSERT INTO interactionHandle (spanID, handle, app, contact, name)
            \(interactionHandles(id: "NEW.id", value: "NEW.value", from: ""));
        END;
        CREATE TRIGGER event_interactionHandle AFTER INSERT ON event WHEN NEW.kind = 'interaction' BEGIN
            INSERT INTO interactionHandle (eventID, handle, app, contact, name)
            \(interactionHandles(id: "NEW.id", value: "NEW.value", from: ""));
        END;
        INSERT INTO interactionHandle (spanID, handle, app, contact, name)
        \(interactionHandles(id: "row.id", value: "row.value", from: "span AS row,", where: "row.kind = 'interaction' AND"));
        INSERT INTO interactionHandle (eventID, handle, app, contact, name)
        \(interactionHandles(id: "row.id", value: "row.value", from: "event AS row,", where: "row.kind = 'interaction' AND"));
        """),
        // Handles are found by their contact only by reading each handle's own rows: which
        // handles are one person's is for the user's contacts to say, read when people are
        // shown, so no search goes from a contact to its handles.
        Migration("handlesNotByContact", sql: """
        DROP INDEX interactionHandle_contact;
        """),
        // An app's look is kept for every app the library has records of, the apps of the
        // user's other devices among them, with the name it had; the records are found by
        // app through an index of each table. What Apple's lookup said of an app is kept by
        // the app's bundle identifier in lower case: the name, seller and artwork it gave,
        // or none when it knew no such app, with when it was asked and until when its
        // answer holds.
        Migration("applicationsOfEveryDevice", sql: """
        ALTER TABLE application ADD COLUMN name TEXT;
        CREATE INDEX span_bundleID ON span(json_extract(value, '$.bundleID'));
        CREATE INDEX event_bundleID ON event(json_extract(value, '$.bundleID'));
        CREATE TABLE storeApplication (
            bundleID TEXT PRIMARY KEY,
            storefront TEXT NOT NULL,
            askedDate REAL NOT NULL,
            expiryDate REAL NOT NULL,
            storeID INTEGER,
            name TEXT,
            seller TEXT,
            artworkURL TEXT,
            artwork BLOB
        );
        """),
        // The moments the user marks are named for what the app calls them: markers.
        Migration("markers", sql: """
        ALTER TABLE star RENAME TO marker;
        """),
        // The pictures of what played, each kept once by the SHA-256 of its bytes, which the
        // value of a span of kind `nowPlaying` names. The title, artist and album of what
        // played are a reading, as every text is, so that search finds them;
        // `describePlays` gives the spans stored before this version theirs.
        Migration("artwork", sql: """
        CREATE TABLE artwork (
            name TEXT PRIMARY KEY,
            data BLOB NOT NULL,
            type TEXT
        ) WITHOUT ROWID;
        """, then: { database, _ in try describePlays(database) }),
        // A span of sound in use names, beside the process, the app the process worked for,
        // as every record about an app does: `$.bundleID`. Before, it named the process
        // alone, and the app was read from it as the process's own identifier without
        // `.helper`. The spans stored then get that reading where the library holds other
        // records of an app by that identifier; the others, WebKit's process among them,
        // keep no app. What played names the media service's client, which can be a helper,
        // so its records do not count.
        Migration("soundApplications", sql: """
        UPDATE span SET value = json_set(span.value, '$.bundleID', app.bundleID)
        FROM (
            SELECT id, CASE WHEN substr(identifier, -7) = '.helper' THEN substr(identifier, 1, length(identifier) - 7) ELSE identifier END AS bundleID
            FROM span
            WHERE kind IN ('audioInputInUse', 'audioOutputInUse') AND identifier IS NOT NULL
        ) AS app
        WHERE span.id = app.id
            AND (EXISTS (
                    SELECT 1 FROM span AS other WHERE json_extract(other.value, '$.bundleID') = app.bundleID
                        AND other.kind NOT IN ('audioInputInUse', 'audioOutputInUse', 'nowPlaying')
                ) OR EXISTS (SELECT 1 FROM event WHERE json_extract(event.value, '$.bundleID') = app.bundleID AND event.kind != 'nowPlaying'));
        """),
        // A conversation is a thing: the identifier the system gave of it, in its app, and
        // whether the system calls it a group. A message belongs to one where the system
        // gave the identifier with it (`interactionConversation`), and to none otherwise.
        // Every handle an interaction lists is a participant of it, with its role (`sender`,
        // `recipient` or `contact`) and the direction of the interaction, the recipients of
        // a message received among them; this takes the place of `interactionHandle`, which
        // left those out. The user's own handles are among the recipients, unmarked; they
        // are worked out when asked (`ownHandles()`), by the index of the recipients of what
        // was received. A handle that is not a phone number or an address is an app's own
        // identifier and holds only in that app (`app`, its bundle identifier in lower case,
        // as the case of the system's names varies). `contact` is the system's identifier
        // of the contact the handle belongs to, where the role has one handle and one
        // contact, so that the two are known to go together. The rows are made by triggers
        // from the value of each interaction stored, so that every way in (the import, a
        // span cut in pieces) keeps them, and go with it; a conversation goes with its last
        // message.
        Migration("conversations", sql: """
        DROP TRIGGER span_interactionHandle;
        DROP TRIGGER event_interactionHandle;
        DROP TABLE interactionHandle;
        CREATE TABLE conversation (
            id INTEGER PRIMARY KEY,
            app TEXT NOT NULL,
            identifier TEXT NOT NULL,
            isGroup INTEGER,
            UNIQUE (app, identifier)
        );
        CREATE TABLE interactionConversation (
            spanID INTEGER REFERENCES span(id) ON DELETE CASCADE,
            eventID INTEGER REFERENCES event(id) ON DELETE CASCADE,
            conversationID INTEGER NOT NULL REFERENCES conversation(id)
        );
        CREATE INDEX interactionConversation_conversationID ON interactionConversation(conversationID);
        CREATE INDEX interactionConversation_spanID ON interactionConversation(spanID) WHERE spanID IS NOT NULL;
        CREATE INDEX interactionConversation_eventID ON interactionConversation(eventID) WHERE eventID IS NOT NULL;
        CREATE TRIGGER interactionConversation_last AFTER DELETE ON interactionConversation
        WHEN NOT EXISTS (SELECT 1 FROM interactionConversation WHERE conversationID = OLD.conversationID) BEGIN
            DELETE FROM conversation WHERE id = OLD.conversationID;
        END;
        CREATE TABLE interactionParticipant (
            spanID INTEGER REFERENCES span(id) ON DELETE CASCADE,
            eventID INTEGER REFERENCES event(id) ON DELETE CASCADE,
            handle TEXT NOT NULL,
            app TEXT,
            role TEXT NOT NULL,
            direction TEXT,
            contact TEXT,
            name TEXT
        );
        CREATE INDEX interactionParticipant_handle ON interactionParticipant(handle, app);
        CREATE INDEX interactionParticipant_spanID ON interactionParticipant(spanID) WHERE spanID IS NOT NULL;
        CREATE INDEX interactionParticipant_eventID ON interactionParticipant(eventID) WHERE eventID IS NOT NULL;
        CREATE INDEX interactionParticipant_received ON interactionParticipant(handle, app) WHERE role = 'recipient' AND direction = 'received';
        CREATE INDEX interactionParticipant_name ON interactionParticipant(name) WHERE name IS NOT NULL;
        CREATE TRIGGER span_interaction AFTER INSERT ON span WHEN NEW.kind = 'interaction' BEGIN
            \(interactionConversations(column: "spanID", id: "NEW.id", value: "NEW.value", from: "", where: "1"));
            INSERT INTO interactionParticipant (spanID, handle, app, role, direction, contact, name)
            \(interactionParticipants(id: "NEW.id", value: "NEW.value", from: ""));
        END;
        CREATE TRIGGER event_interaction AFTER INSERT ON event WHEN NEW.kind = 'interaction' BEGIN
            \(interactionConversations(column: "eventID", id: "NEW.id", value: "NEW.value", from: "", where: "1"));
            INSERT INTO interactionParticipant (eventID, handle, app, role, direction, contact, name)
            \(interactionParticipants(id: "NEW.id", value: "NEW.value", from: ""));
        END;
        \(interactionConversations(column: "spanID", id: "row.id", value: "row.value", from: "FROM span AS row", where: "row.kind = 'interaction'"));
        \(interactionConversations(column: "eventID", id: "row.id", value: "row.value", from: "FROM event AS row", where: "row.kind = 'interaction'"));
        INSERT INTO interactionParticipant (spanID, handle, app, role, direction, contact, name)
        \(interactionParticipants(id: "row.id", value: "row.value", from: "span AS row,", where: "row.kind = 'interaction' AND"));
        INSERT INTO interactionParticipant (eventID, handle, app, role, direction, contact, name)
        \(interactionParticipants(id: "row.id", value: "row.value", from: "event AS row,", where: "row.kind = 'interaction' AND"));
        """),
        // The times what an app played was left out, for a private window of the app: what
        // the system reported of this Mac's plays then is left out too, found by where each
        // such time ends.
        Migration("playsLeftOutByEnd", sql: """
        CREATE INDEX span_nowPlayingLeftOutEnd ON span(deviceID, endDate) WHERE kind = 'unavailable' AND identifier = 'nowPlaying';
        """),
        // The files that no row names any more and are still to be removed from the disk, by
        // their paths in the library's folder: written in the transaction that stops naming a
        // file (or, for a file being made, before it is made), and cleared once the file is
        // gone, so that a file is removed even when the app stops in between.
        Migration("filesToRemove", sql: """
        CREATE TABLE fileToRemove (path TEXT PRIMARY KEY) WITHOUT ROWID;
        """),
        // How many times reading a frame's text did not finish, so that a frame that never
        // finishes waits behind those that have been tried less.
        Migration("textTries", sql: """
        ALTER TABLE frame ADD COLUMN textTries INTEGER NOT NULL DEFAULT 0;
        DROP INDEX frame_awaitingText;
        CREATE INDEX frame_awaitingText ON frame(textState, textTries, id DESC) WHERE textState IN (0, 3);
        """),
        // An interaction has a row of its own (`interaction`): its conversation, where it has
        // one, in the place of `interactionConversation`, and its label. A label is what the
        // interaction's title and group name are made of (`interactionLabel(of:)`), kept
        // once: a person's thousands of messages have a few hundred labels, and words typed
        // beside the person are looked for in the labels, not in every value. A label goes
        // with its last interaction, as a conversation does.
        //
        // The readings that show an entry are found through `entryUse` and the uses of the
        // newest readings in memory (`EntryUseIndex`), not through an index of every use by
        // entry, which changed a page of its own for nearly every use stored. The uses are
        // made again without the constraint on their entry: it needed that index to look
        // for a deleted entry's uses, and an entry goes only when no use holds it
        // (`deleteOrphanedRows`).
        //
        // The spans that hold a time are found by an R*Tree over their start and end
        // (Beckmann and others, 1990; SQLite's `rtree`), not among every span that began
        // before it. The tree keeps its bounds as 32-bit numbers, rounded outward, so it
        // gives a few spans more than asked and the span's own dates decide. A span still
        // open ends at the tree's far future.
        //
        // The index of spans by the reading they hold holds their dates too, so that the
        // readings that spans held in a stretch are read from the index alone.
        Migration("interactions", sql: """
        CREATE TABLE readingPassageNew (
            readingID INTEGER NOT NULL REFERENCES reading(id) ON DELETE CASCADE,
            position INTEGER NOT NULL,
            passageID INTEGER NOT NULL,
            part INTEGER NOT NULL,
            entryID INTEGER,
            PRIMARY KEY (readingID, position)
        ) WITHOUT ROWID;
        INSERT INTO readingPassageNew (readingID, position, passageID, part, entryID)
        SELECT readingID, position, passageID, part, entryID FROM readingPassage ORDER BY readingID, position;
        DROP TABLE readingPassage;
        ALTER TABLE readingPassageNew RENAME TO readingPassage;
        CREATE INDEX readingPassage_passageWithoutEntry ON readingPassage(passageID) WHERE entryID IS NULL;
        CREATE TABLE entryUse (
            entryID INTEGER NOT NULL,
            isBehind INTEGER NOT NULL,
            readingID INTEGER NOT NULL,
            position INTEGER NOT NULL,
            PRIMARY KEY (entryID, isBehind, readingID DESC, position)
        ) WITHOUT ROWID;
        INSERT INTO entryUse (entryID, isBehind, readingID, position)
        SELECT entryID, part = \(TextReading.Part.elsewhere.rawValue), readingID, position FROM readingPassage WHERE entryID IS NOT NULL
        ORDER BY 1, 2, 3 DESC, 4;
        INSERT INTO property (name, value) VALUES ('entryUseReading', (SELECT CAST(COALESCE(MAX(readingID), 0) AS TEXT) FROM readingPassage))
        ON CONFLICT (name) DO UPDATE SET value = excluded.value;
        DROP INDEX span_reading;
        CREATE INDEX span_reading ON span(json_extract(value, '$.reading'), startDate, endDate);
        CREATE VIRTUAL TABLE spanTime USING rtree(id, startDate, endDate);
        INSERT INTO spanTime (id, startDate, endDate) SELECT id, startDate, COALESCE(endDate, \(openSpanEnd)) FROM span;
        CREATE TRIGGER span_timeInsert AFTER INSERT ON span BEGIN
            INSERT INTO spanTime (id, startDate, endDate) VALUES (NEW.id, NEW.startDate, COALESCE(NEW.endDate, \(openSpanEnd)));
        END;
        CREATE TRIGGER span_timeUpdate AFTER UPDATE OF startDate, endDate ON span BEGIN
            UPDATE spanTime SET startDate = NEW.startDate, endDate = COALESCE(NEW.endDate, \(openSpanEnd)) WHERE id = NEW.id;
        END;
        CREATE TRIGGER span_timeDelete AFTER DELETE ON span BEGIN
            DELETE FROM spanTime WHERE id = OLD.id;
        END;
        DROP TRIGGER span_interaction;
        DROP TRIGGER event_interaction;
        CREATE TABLE interactionLabel (
            id INTEGER PRIMARY KEY,
            value TEXT NOT NULL UNIQUE
        );
        CREATE TABLE interaction (
            spanID INTEGER REFERENCES span(id) ON DELETE CASCADE,
            eventID INTEGER REFERENCES event(id) ON DELETE CASCADE,
            conversationID INTEGER REFERENCES conversation(id),
            labelID INTEGER NOT NULL REFERENCES interactionLabel(id)
        );
        \(interactionRows(column: "spanID", id: "row.id", value: "row.value", from: "FROM span AS row", where: "row.kind = 'interaction'"));
        \(interactionRows(column: "eventID", id: "row.id", value: "row.value", from: "FROM event AS row", where: "row.kind = 'interaction'"));
        DROP TABLE interactionConversation;
        CREATE INDEX interaction_spanID ON interaction(spanID) WHERE spanID IS NOT NULL;
        CREATE INDEX interaction_eventID ON interaction(eventID) WHERE eventID IS NOT NULL;
        CREATE INDEX interaction_conversationID ON interaction(conversationID) WHERE conversationID IS NOT NULL;
        CREATE INDEX interaction_labelID ON interaction(labelID);
        CREATE TRIGGER interaction_last AFTER DELETE ON interaction BEGIN
            DELETE FROM conversation WHERE id = OLD.conversationID
                AND NOT EXISTS (SELECT 1 FROM interaction WHERE conversationID = OLD.conversationID);
            DELETE FROM interactionLabel WHERE id = OLD.labelID AND NOT EXISTS (SELECT 1 FROM interaction WHERE labelID = OLD.labelID);
        END;
        CREATE TRIGGER span_interaction AFTER INSERT ON span WHEN NEW.kind = 'interaction' BEGIN
            \(interactionRows(column: "spanID", id: "NEW.id", value: "NEW.value", from: "", where: "1"));
            INSERT INTO interactionParticipant (spanID, handle, app, role, direction, contact, name)
            \(interactionParticipants(id: "NEW.id", value: "NEW.value", from: ""));
        END;
        CREATE TRIGGER event_interaction AFTER INSERT ON event WHEN NEW.kind = 'interaction' BEGIN
            \(interactionRows(column: "eventID", id: "NEW.id", value: "NEW.value", from: "", where: "1"));
            INSERT INTO interactionParticipant (eventID, handle, app, role, direction, contact, name)
            \(interactionParticipants(id: "NEW.id", value: "NEW.value", from: ""));
        END;
        """),
        // Nothing looks for the times what an app played was left out any more.
        Migration("playsLeftOutByEndDropped", sql: """
        DROP INDEX span_nowPlayingLeftOutEnd;
        """),
        // A run of the log that ended without closing its spans ended at the last thing it
        // wrote, not at its last checkpoint before that (`resumeActivity`). Each stretch the
        // log was not written that began at a checkpoint (its resolution is not zero) begins
        // instead at the last thing the run wrote after it, and the spans of the run ended at
        // the checkpoint end there too. What the run wrote is told from what the next run
        // wrote before its log began by the order of the rows: a span of the run was stored
        // before the stretch, and a frame of the run shows a window the run stored. A frame
        // with no window, and an event, are the run's only within the checkpoint's
        // resolution, when the next run had not begun. A pause the run left open and that
        // was ended at the checkpoint is not such a stretch: one with its resolution, written
        // after it, begins at its end. A stretch already stored is never one of the run's
        // spans. The start keeps the coarser of its uncertainty and what is left of the
        // checkpoint's, and the start's own was at most the polling interval.
        //
        // Then the stretch is a pause when recording was paused at its new start and the next
        // run began paused; a frame of the next run within a stretch the app did not run ends
        // it; and a span of what played that a run left open, which the log closed only under
        // its own source before, ends where the next stretch without the log begins: a pause
        // or a quit would have closed it.
        Migration("logRunEnds", sql: """
        CREATE TEMP TABLE logGap AS
        SELECT gap.id, gap.deviceID, gap.source, gap.startDate AS checkpoint, gap.resolution AS checkpointResolution,
            \(lastWritten(
                after: "gap.startDate", before: "gap.endDate", deviceID: "gap.deviceID", sources: writtenSources,
                run: (id: "gap.id", horizon: "gap.startDate + gap.resolution")
            )) AS endDate
        FROM span AS gap
        WHERE gap.kind = 'unavailable' AND gap.identifier = 'activity' AND gap.resolution > 0 AND gap.endDate IS NOT NULL
            AND NOT (json_extract(gap.value, '$.reason') = 'paused' AND EXISTS (
                SELECT 1 FROM span AS after WHERE after.kind = 'unavailable' AND after.identifier = 'activity' AND after.deviceID = gap.deviceID
                    AND after.source = gap.source AND after.id > gap.id AND after.startDate = gap.endDate AND after.resolution = gap.resolution
            ));
        CREATE TEMP TABLE runEnd AS SELECT * FROM temp.logGap WHERE endDate > checkpoint;
        UPDATE span SET endDate = MAX(run.endDate, span.startDate),
            resolution = MAX(run.checkpoint + run.checkpointResolution - run.endDate, \(ActivityRecorder.pollingInterval))
        FROM temp.runEnd AS run
        WHERE span.deviceID = run.deviceID AND span.source IN \(writtenSources) AND span.id < run.id
            AND span.resolution = run.checkpointResolution AND span.endDate = MAX(run.checkpoint, span.startDate) AND span.startDate <= run.endDate
            AND span.id NOT IN (SELECT id FROM temp.logGap)
            AND NOT (span.kind = 'unavailable' AND span.identifier = 'activity' AND json_extract(span.value, '$.reason') = 'notRunning');
        UPDATE span SET startDate = run.endDate, resolution = MAX(run.checkpoint + run.checkpointResolution - run.endDate, 0)
        FROM temp.runEnd AS run WHERE span.id = run.id;
        UPDATE span SET value = '{"reason":"paused"}'
        WHERE id IN (SELECT id FROM temp.runEnd) AND json_extract(value, '$.reason') = 'notRunning'
            AND EXISTS (
                SELECT 1 FROM span AS pause WHERE pause.kind = 'unavailable' AND pause.identifier = 'activity' AND pause.deviceID = span.deviceID
                    AND pause.source = span.source AND pause.id < span.id AND json_extract(pause.value, '$.reason') = 'paused'
                    AND pause.startDate <= span.startDate AND pause.endDate >= span.startDate
            )
            AND EXISTS (
                SELECT 1 FROM span AS pause WHERE pause.kind = 'unavailable' AND pause.identifier = 'activity' AND pause.deviceID = span.deviceID
                    AND pause.source = span.source AND pause.id > span.id AND json_extract(pause.value, '$.reason') = 'paused'
                    AND pause.startDate = span.endDate
            );
        DROP TABLE temp.runEnd;
        DROP TABLE temp.logGap;
        UPDATE span SET endDate = (
            SELECT MIN(date) FROM frame WHERE date > span.startDate AND date < span.endDate AND (windowSpanID IS NULL OR windowSpanID > span.id)
        )
        WHERE kind = 'unavailable' AND identifier = 'activity' AND json_extract(value, '$.reason') = 'notRunning' AND EXISTS (
            SELECT 1 FROM frame WHERE date > span.startDate AND date < span.endDate AND (windowSpanID IS NULL OR windowSpanID > span.id)
        );
        UPDATE span SET (endDate, resolution) = (
            SELECT MAX(gap.startDate, span.startDate), MAX(span.resolution, gap.resolution) FROM span AS gap
            WHERE gap.kind = 'unavailable' AND gap.identifier = 'activity' AND gap.deviceID = span.deviceID AND gap.id > span.id
                AND json_extract(gap.value, '$.reason') IN ('notRunning', 'paused') AND gap.startDate >= span.startDate
                AND gap.endDate IS NOT NULL
            ORDER BY gap.id LIMIT 1
        )
        WHERE endDate IS NULL AND source IN \(nowPlayingSources) AND EXISTS (
            SELECT 1 FROM span AS gap
            WHERE gap.kind = 'unavailable' AND gap.identifier = 'activity' AND gap.deviceID = span.deviceID AND gap.id > span.id
                AND json_extract(gap.value, '$.reason') IN ('notRunning', 'paused') AND gap.startDate >= span.startDate
                AND gap.endDate IS NOT NULL
        );
        """, then: { database, _ in
            // A stretch this entry found to be a pause leaves out what the system reported then.
            try nameTheAppNotRunning(database, application: .current)
            try cutImportedWhilePaused(database)
        }),
        // What the log said of the stretches in which Now Playing could not be read was a
        // guess: it took sound from any app that had once played an item for a sign that an
        // item played. The source now judges by the system's own players alone, and nothing
        // tells a stretch it judged rightly from one it did not. A play that macOS reported
        // with no app is no play: it names nothing that played. The text and pictures such a
        // play named are deleted with the rows nothing uses, at the next launch.
        Migration("nowPlayingGuessesDropped", sql: """
        DELETE FROM span WHERE kind = 'unavailable' AND identifier = '\(NowPlayingSource.identifier)'
            AND json_extract(value, '$.reason') = '\(NowPlayingSource.notAnsweringReason)';
        DELETE FROM span WHERE kind = '\(SpanRecord.nowPlayingKind)' AND source = '\(BiomeStream.nowPlaying.source)'
            AND COALESCE(json_extract(value, '$.bundleID'), '') = '';
        INSERT OR REPLACE INTO property (name, value) SELECT '\(orphanedRowsProperty)', '1' WHERE changes() > 0;
        """),
        // The pauses of recording leave out what the system reported of the other devices too.
        Migration("importedOfEveryDeviceLeftOutWhilePaused", sql: "", then: { database, _ in try cutImportedWhilePaused(database) }),
        // Older readers would show an exclusion as activity of the excluded app. Each import
        // needs the recording rules in time order, without a walk over the activity itself.
        Migration("appExclusionIntervals", sql: """
        CREATE INDEX span_importBoundaries ON span(deviceID, startDate) WHERE kind = 'appExclusion' OR (
            kind = 'unavailable' AND identifier IN ('reportedActivity', 'nowPlaying') AND json_extract(value, '$.reason') = 'turnedOff'
        );
        """),
        // One report can describe several spans separated by pauses. Each span
        // keeps the origin even if an earlier piece is removed by retention.
        Migration("originsOfPausedReports", sql: """
        CREATE TABLE importOriginNew (
            segmentID INTEGER NOT NULL REFERENCES importSegment(id) ON DELETE CASCADE,
            offset INTEGER NOT NULL,
            length INTEGER NOT NULL,
            spanID INTEGER REFERENCES span(id) ON DELETE CASCADE,
            eventID INTEGER REFERENCES event(id) ON DELETE CASCADE,
            part INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (segmentID, offset, part)
        ) WITHOUT ROWID;
        INSERT INTO importOriginNew (segmentID, offset, length, spanID, eventID)
            SELECT segmentID, offset, length, spanID, eventID FROM importOrigin;
        DROP TABLE importOrigin;
        ALTER TABLE importOriginNew RENAME TO importOrigin;
        CREATE INDEX importOrigin_spanID ON importOrigin(spanID) WHERE spanID IS NOT NULL;
        CREATE INDEX importOrigin_eventID ON importOrigin(eventID) WHERE eventID IS NOT NULL;
        INSERT OR REPLACE INTO property (name, value) SELECT 'orphanedRowsLeft', '1' WHERE EXISTS (
            SELECT 1 FROM reading WHERE source = 'nowPlaying' AND id NOT IN (
                SELECT json_extract(value, '$.reading') FROM span WHERE kind = 'nowPlaying' AND json_extract(value, '$.reading') IS NOT NULL
            )
        );
        """, then: { database, _ in try restorePausedOrigins(database) }),
        // Each remaining piece needs the part key added by originsOfPausedReports.
        Migration("playsOutsideLocalRecordings", sql: "", then: { database, _ in
            let devices = try database.query(
                """
                SELECT DISTINCT deviceID FROM span INDEXED BY span_nowPlaying
                WHERE kind = 'nowPlaying' AND source IN ('NowPlayingHelper', 'NowPlayingScript')
                """
            ) { $0.integer(0) }
            for device in devices { try separatePlays(of: device, in: database) }
        }),
        // A sound is one track: what one app played, what the Mac played for no app, or what
        // the microphones heard, each in a file of its own (`soundFile`). The speech of an
        // app's sound names the app, and a search kept to some apps looks it up by this index
        // as it does their windows (`span_speechApplication`). A sound recorded
        // before held two tracks in one file: what the Mac played, every app together, and
        // the microphones. Each becomes a sound of its own over the same file: the first
        // keeps its row as a `mixed` track, the second is a new `microphone` row at track 1
        // of the file, and the windows and speech of the microphone go with it. The speech
        // of the Mac's track names its track `mixed`.
        Migration("soundTracks", sql: """
        CREATE TABLE soundFile (
            id INTEGER PRIMARY KEY,
            relativePath TEXT NOT NULL,
            byteCount INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO soundFile (id, relativePath, byteCount) SELECT id, relativePath, byteCount FROM sound;
        CREATE TEMP TABLE microphoneSound AS SELECT id AS soundID, id + (SELECT MAX(id) FROM sound) AS microphoneID FROM sound;
        CREATE TABLE newSound (
            id INTEGER PRIMARY KEY,
            fileID INTEGER NOT NULL REFERENCES soundFile(id),
            trackIndex INTEGER NOT NULL DEFAULT 0,
            track TEXT NOT NULL,
            bundleID TEXT,
            startDate REAL NOT NULL,
            endDate REAL,
            textState INTEGER NOT NULL DEFAULT 0,
            CHECK ((track = 'application') = (bundleID IS NOT NULL))
        );
        INSERT INTO newSound (id, fileID, trackIndex, track, startDate, endDate, textState)
        SELECT id, id, 0, 'mixed', startDate, endDate, textState FROM sound;
        INSERT INTO newSound (id, fileID, trackIndex, track, startDate, endDate, textState)
        SELECT microphone.microphoneID, sound.id, 1, 'microphone', sound.startDate, sound.endDate, sound.textState
        FROM sound JOIN temp.microphoneSound AS microphone ON microphone.soundID = sound.id;
        CREATE TABLE newSoundWindow (
            soundID INTEGER NOT NULL REFERENCES sound(id) ON DELETE CASCADE,
            start INTEGER NOT NULL,
            end INTEGER NOT NULL,
            PRIMARY KEY (soundID, start)
        ) WITHOUT ROWID;
        INSERT INTO newSoundWindow (soundID, start, end)
        SELECT CASE window.track WHEN 'microphone' THEN microphone.microphoneID ELSE window.soundID END, window.start, window.end
        FROM soundWindow AS window JOIN temp.microphoneSound AS microphone ON microphone.soundID = window.soundID;
        UPDATE span SET value = json_set(span.value, '$.sound', microphone.microphoneID)
        FROM temp.microphoneSound AS microphone
        WHERE span.kind = 'speech' AND span.identifier = 'microphone' AND json_extract(span.value, '$.sound') = microphone.soundID;
        UPDATE span SET identifier = 'mixed' WHERE kind = 'speech' AND identifier = 'system';
        DROP TABLE temp.microphoneSound;
        DROP TABLE soundWindow;
        DROP TABLE sound;
        ALTER TABLE newSound RENAME TO sound;
        ALTER TABLE newSoundWindow RENAME TO soundWindow;
        CREATE INDEX sound_startDate ON sound(startDate);
        CREATE INDEX sound_notRead ON sound(id) WHERE textState = 0;
        CREATE INDEX sound_fileID ON sound(fileID);
        CREATE INDEX sound_application ON sound(lower(bundleID)) WHERE bundleID IS NOT NULL;
        CREATE INDEX span_speechApplication ON span(json_extract(value, '$.bundleID'), startDate) WHERE kind = 'speech';
        """, rebuildsTables: true, then: { database, location in
            // Later files also hold the echo reference. It was never transcribed.
            let files = try database.query("SELECT id, relativePath FROM soundFile") { ($0.integer(0), $0.text(1)) }
            for (id, path) in files where SoundFileReader.hasPlaybackTrack(in: location.soundURL(relativePath: path)) {
                try database.run(
                    """
                    INSERT INTO sound (fileID, trackIndex, track, startDate, endDate, textState)
                    SELECT fileID, 2, 'played', startDate, endDate, ? FROM sound WHERE id = ?
                    """,
                    TextState.read.rawValue, id
                )
            }
        }),
        // Keep background work in priority order without sorting the entire backlog at each interruption.
        Migration("missingReadingsFirst", sql: """
        DROP INDEX frame_awaitingText;
        CREATE INDEX frame_awaitingText ON frame((readingID IS NULL AND textTries <= 1) DESC, textState, textTries, id DESC)
        WHERE textState IN (0, 3);
        """),
        // A walk of the date index reads each frame's window without visiting the frame's row,
        // and takes frames of one date in the order of their numbers.
        Migration("windowsInTheDateIndex", sql: """
        DROP INDEX frame_date;
        CREATE INDEX frame_date ON frame(date, id, windowSpanID);
        """),
        // A request of the user's to delete recordings, kept until it is done: of the apps in
        // `apps` (a JSON array of identifiers) or, without, of all; `moment` is when it was asked
        // for. A request's number is never given again, so that an answer to an alert about one
        // never stands for another. Each file to remove names the request that left it, if one
        // did. A file is looked up by its path before it goes. The longest uncertainty of a kind
        // of state is read from an index, to bound the states of a recording's time by the R*Tree of
        // spans, and the sounds of a state's time are found by an R*Tree of their own, however
        // long a sound is.
        Migration("deletionRequests", sql: """
        CREATE TABLE deletion (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            apps TEXT,
            moment REAL NOT NULL,
            rowsGone INTEGER NOT NULL DEFAULT 0,
            problem TEXT,
            isTold INTEGER NOT NULL DEFAULT 0
        );
        ALTER TABLE fileToRemove ADD COLUMN deletionID INTEGER REFERENCES deletion(id) ON DELETE SET NULL;
        CREATE INDEX fileToRemove_deletion ON fileToRemove(deletionID) WHERE deletionID IS NOT NULL;
        CREATE INDEX chunk_relativePath ON chunk(relativePath COLLATE NOCASE);
        CREATE INDEX soundFile_relativePath ON soundFile(relativePath COLLATE NOCASE);
        CREATE INDEX span_resolution ON span(kind, resolution) WHERE kind IN ('window', 'audioInputInUse', 'audioOutputInUse');
        CREATE VIRTUAL TABLE soundTime USING rtree(id, startDate, endDate);
        INSERT INTO soundTime (id, startDate, endDate) SELECT id, startDate, COALESCE(endDate, \(openSpanEnd)) FROM sound;
        CREATE TRIGGER sound_timeInsert AFTER INSERT ON sound BEGIN
            INSERT INTO soundTime (id, startDate, endDate) VALUES (NEW.id, NEW.startDate, COALESCE(NEW.endDate, \(openSpanEnd)));
        END;
        CREATE TRIGGER sound_timeUpdate AFTER UPDATE OF startDate, endDate ON sound BEGIN
            UPDATE soundTime SET startDate = NEW.startDate, endDate = COALESCE(NEW.endDate, \(openSpanEnd)) WHERE id = NEW.id;
        END;
        CREATE TRIGGER sound_timeDelete AFTER DELETE ON sound BEGIN
            DELETE FROM soundTime WHERE id = OLD.id;
        END;
        """),
        // The uses of sound of a process, without reading those of every other.
        Migration("soundUsesByProcess", sql: """
        CREATE INDEX span_soundUse ON span(identifier) WHERE kind IN ('audioInputInUse', 'audioOutputInUse');
        """),
        // Where the stretch begins that a request deletes; none for everything before its moment.
        Migration("deletedStretches", sql: """
        ALTER TABLE deletion ADD COLUMN startDate REAL;
        """),
        // A frame names the reader that read its text, so that text read by one reader can be
        // told from text read by another: a frame that waits to be read again by a new reader
        // keeps its text, and the reader of it, until it is. The frames read until now were
        // read by the reader the library was prepared for (`prepareText(for:)` makes every frame
        // read wait again when the reader changes, before any is read). The reader of the text
        // of a frame that is not read, cannot be read or did not finish is not known.
        Migration("frameTextReaders", sql: """
        CREATE TABLE textReader (id INTEGER PRIMARY KEY, provenance TEXT NOT NULL UNIQUE);
        ALTER TABLE frame ADD COLUMN textReaderID INTEGER REFERENCES textReader(id);
        INSERT INTO textReader (provenance) SELECT value FROM property WHERE name = 'textProvenance';
        UPDATE frame SET textReaderID = (SELECT id FROM textReader) WHERE textState = 1;
        """),
        // The documents whose windows went or changed, so that the index of words gives
        // their entries again with the names of only the apps whose windows are left
        // (`EntryText.applications`). A document that goes takes its note with it. A note
        // made again takes a higher number, and no number is given twice, also once every note
        // has gone, so that the index acknowledges only the notes it read
        // (`finishedApplicationChanges(through:)`).
        Migration("documentApplicationChanges", sql: """
        CREATE TABLE documentApplicationChange (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            readingID INTEGER NOT NULL UNIQUE REFERENCES reading(id) ON DELETE CASCADE
        );
        CREATE TRIGGER span_windowDelete AFTER DELETE ON span
        WHEN OLD.kind = '\(SpanRecord.windowKind)' AND json_extract(OLD.value, '$.reading') IS NOT NULL BEGIN
            INSERT OR REPLACE INTO documentApplicationChange (readingID)
            SELECT id FROM reading WHERE id = json_extract(OLD.value, '$.reading');
        END;
        CREATE TRIGGER span_windowUpdate AFTER UPDATE OF kind, value ON span
        WHEN OLD.kind = '\(SpanRecord.windowKind)' AND json_extract(OLD.value, '$.reading') IS NOT NULL AND (
            NEW.kind IS NOT OLD.kind
            OR json_extract(NEW.value, '$.reading') IS NOT json_extract(OLD.value, '$.reading')
            OR json_extract(NEW.value, '$.applicationName') IS NOT json_extract(OLD.value, '$.applicationName')
            OR json_extract(NEW.value, '$.bundleID') IS NOT json_extract(OLD.value, '$.bundleID')
        ) BEGIN
            INSERT OR REPLACE INTO documentApplicationChange (readingID)
            SELECT id FROM reading WHERE id = json_extract(OLD.value, '$.reading');
        END;
        """),
        // The files and code that make the pictures' vectors are named apart from those that find
        // the pictures (`PictureProvenance`). Until now one name stood for both. A frame that an
        // earlier version looked at waits after those that nobody looked at.
        Migration("pictureVectorProvenance", sql: """
        INSERT INTO property (name, value) SELECT 'pictureVectorProvenance', value FROM property WHERE name = 'pictureProvenance';
        DROP INDEX frame_picturesNotLookedAt;
        CREATE INDEX frame_awaitingPictures ON frame(pictureState, id DESC) WHERE pictureState IN (0, 3);
        """),
    ]

    /// The SQL condition of the partial index `span_resolution`, word for word (migration
    /// `deletionRequests`), on the column `kind` of a span: the kinds whose longest uncertainty
    /// it holds. A statement may use that index only when it holds this. Without statistics,
    /// SQLite takes an index of every span by its kind for any statement of spans of one kind,
    /// over the index made for that statement; a partial index cannot be taken so.
    private static func isResolutionKind(_ kind: String = "kind") -> String {
        "\(kind) IN ('\(SpanRecord.windowKind)', '\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)')"
    }

    /// Where the R*Tree of spans by time (`spanTime`) ends a span that is still open: far
    /// beyond any date, and within its 32-bit numbers.
    static let openSpanEnd = "1e38"

    /// The statements of the entry `conversations` that keep the conversation of one message, or of
    /// every message of `rows`: the conversation itself when it is not kept yet, with what the
    /// first message stored says of it, and that the message belongs to it. A message has
    /// one when the system gave its identifier.
    private static func interactionConversations(column: String, id: String, value: String, from rows: String, where condition: String) -> String {
        let conversation = Conversation(value: value)
        return """
            \(conversation.insertion(id: id, from: rows, where: condition));
            INSERT INTO interactionConversation (\(column), conversationID)
            SELECT \(id), (\(conversation.kept)) \(rows) WHERE \(conversation.holds(condition))
            """
    }

    /// The SQL of the conversation of an interaction, from its value.
    private struct Conversation {
        let value: String

        private var app: String { "lower(json_extract(\(value), '$.bundleID'))" }
        private var identifier: String { "json_extract(\(value), '$.groupIdentifier')" }
        /// The identifier of the conversation as kept.
        var kept: String { "SELECT conversation.id FROM conversation WHERE conversation.app = \(app) AND conversation.identifier = \(identifier)" }

        /// Whether the interaction is a message of a conversation, besides the condition.
        func holds(_ condition: String) -> String {
            """
            \(condition) AND json_extract(\(value), '$.type') = 'INSendMessageIntent'
                AND json_extract(\(value), '$.bundleID') IS NOT NULL AND COALESCE(\(identifier), '') != ''
            """
        }

        /// The statement that keeps the conversation of one message, or of every message of
        /// `rows`, when it is not kept yet, with what the first message stored says of it.
        func insertion(id: String, from rows: String, where condition: String) -> String {
            // The statement does not lean on a conflict clause: inside a trigger, the clause of
            // the statement that fired it would take its place.
            let new = "SELECT \(app) AS app, \(identifier) AS identifier, json_extract(\(value), '$.isGroup') AS isGroup"
            let unkept = "\(rows) WHERE \(holds(condition)) AND NOT EXISTS (\(kept))"
            // Of many rows, each conversation once, as its first row has it: beside `MIN`, the
            // other columns are those of the row that holds the least.
            return """
                INSERT INTO conversation (app, identifier, isGroup)
                \(rows.isEmpty ? "\(new) \(unkept)" : "SELECT app, identifier, isGroup FROM (\(new), MIN(\(id)) \(unkept) GROUP BY 1, 2)")
                """
        }
    }

    /// The statements that keep the row of one interaction, or of every interaction of
    /// `rows`, in `interaction`: its conversation, as at version 39, and its label, each kept
    /// when it is not kept yet.
    private static func interactionRows(column: String, id: String, value: String, from rows: String, where condition: String) -> String {
        let conversation = Conversation(value: value)
        let label = interactionLabel(of: value)
        let kept = "SELECT interactionLabel.id FROM interactionLabel WHERE interactionLabel.value = \(label)"
        return """
            \(conversation.insertion(id: id, from: rows, where: condition));
            INSERT INTO interactionLabel (value)
            SELECT DISTINCT \(label) \(rows) WHERE \(condition) AND NOT EXISTS (\(kept));
            INSERT INTO interaction (\(column), conversationID, labelID)
            SELECT \(id), CASE WHEN \(conversation.holds("1")) THEN (\(conversation.kept)) END, (\(kept)) \(rows) WHERE \(condition)
            """
    }

    /// The label of an interaction, in SQL, from its value: the value with only what its
    /// title and group name are made of (`InteractionValue.labelRoles`), in a form that is
    /// the same for every interaction with the same title and group.
    private static func interactionLabel(of value: String) -> String {
        let roles = InteractionValue.labelRoles.sorted().map { "'\($0)'" }.joined(separator: ", ")
        let field = { (name: String) in "'\(name)', json_extract(entity.value, '$.\(name)')" }
        // A merge into an empty object (RFC 7396) leaves out the members that are null.
        return """
            json_patch('{}', json_object('type', json_extract(\(value), '$.type'), 'direction', json_extract(\(value), '$.direction'), 'entities', (
                SELECT json_group_array(json(json_patch('{}', json_object(\(["role", "type", "identifier", "name", "title"].map(field).joined(separator: ", "))))) ORDER BY entity.key)
                FROM json_each(\(value), '$.entities') AS entity
                WHERE json_extract(entity.value, '$.role') IN (\(roles)) OR json_extract(entity.value, '$.type') = 'MessageGroup'
            )))
            """
    }

    /// The statement of the entry `conversations` that reads the participants of one interaction, or
    /// of every row of `from`, from the value: one row for each handle it lists.
    private static func interactionParticipants(id: String, value: String, from rows: String, where condition: String = "") -> String {
        // The role of the contacts that go with a role of handles.
        let people = "CASE json_extract(handle.value, '$.role') WHEN 'senderHandle' THEN 'sender' WHEN 'recipientHandles' THEN 'recipients' ELSE 'contacts' END"
        func count(_ role: String) -> String {
            "(SELECT COUNT(*) FROM json_each(\(value), '$.entities') AS other WHERE json_extract(other.value, '$.role') = \(role))"
        }
        return """
            SELECT \(id), json_extract(handle.value, '$.identifier'),
                CASE WHEN json_extract(handle.value, '$.handleType') IN ('phone', 'email') THEN NULL ELSE lower(json_extract(\(value), '$.bundleID')) END,
                CASE json_extract(handle.value, '$.role') WHEN 'senderHandle' THEN 'sender' WHEN 'recipientHandles' THEN 'recipient' ELSE 'contact' END,
                json_extract(\(value), '$.direction'),
                CASE WHEN \(count("json_extract(handle.value, '$.role')")) = 1 AND \(count(people)) = 1 THEN (
                    SELECT json_extract(person.value, '$.identifier') FROM json_each(\(value), '$.entities') AS person
                    WHERE json_extract(person.value, '$.role') = \(people) AND json_extract(person.value, '$.identifier') LIKE '%:ABPerson'
                ) END,
                json_extract(handle.value, '$.name')
            FROM \(rows) json_each(\(value), '$.entities') AS handle
            WHERE \(condition) json_extract(handle.value, '$.type') = 'PersonHandle' AND json_extract(handle.value, '$.identifier') IS NOT NULL
                AND json_extract(handle.value, '$.role') IN ('senderHandle', 'recipientHandles', 'contactHandles')
            """
    }

    /// The statement of schema version 33 that reads the people of one interaction, or of
    /// every row of `from`, from the value: one row for each handle of a counterpart.
    private static func interactionHandles(id: String, value: String, from rows: String, where condition: String = "") -> String {
        // The role of the contacts that go with a role of handles.
        let people = "CASE json_extract(handle.value, '$.role') WHEN 'senderHandle' THEN 'sender' WHEN 'recipientHandles' THEN 'recipients' ELSE 'contacts' END"
        func count(_ role: String) -> String {
            "(SELECT COUNT(*) FROM json_each(\(value), '$.entities') AS other WHERE json_extract(other.value, '$.role') = \(role))"
        }
        return """
            SELECT \(id), json_extract(handle.value, '$.identifier'),
                CASE WHEN json_extract(handle.value, '$.handleType') IN ('phone', 'email') THEN NULL ELSE lower(json_extract(\(value), '$.bundleID')) END,
                CASE WHEN \(count("json_extract(handle.value, '$.role')")) = 1 AND \(count(people)) = 1 THEN (
                    SELECT json_extract(person.value, '$.identifier') FROM json_each(\(value), '$.entities') AS person
                    WHERE json_extract(person.value, '$.role') = \(people) AND json_extract(person.value, '$.identifier') LIKE '%:ABPerson'
                ) END,
                json_extract(handle.value, '$.name')
            FROM \(rows) json_each(\(value), '$.entities') AS handle
            WHERE \(condition) json_extract(handle.value, '$.type') = 'PersonHandle' AND json_extract(handle.value, '$.identifier') IS NOT NULL
                AND (json_extract(handle.value, '$.role') IN ('senderHandle', 'contactHandles')
                    OR (json_extract(handle.value, '$.role') = 'recipientHandles' AND json_extract(\(value), '$.direction') = 'sent'))
            """
    }

    /// Names in each stretch the app did not run the app that keeps the log: the app migrating
    /// the library, since each app keeps a library of its own.
    static func nameTheAppNotRunning(_ database: SQLiteDatabase, application: ApplicationIdentity) throws {
        try database.run(
            """
            UPDATE span SET value = ?
            WHERE kind = '\(SpanRecord.unavailableKind)' AND identifier = '\(ActivityRecorder.logIdentifier)'
                AND json_extract(value, '$.reason') = '\(ActivityRecorder.notRunningReason)' AND json_extract(value, '$.bundleID') IS NULL
            """,
            StateReading.encoded(ActivityRecorder.NotRunningValue(application: application))
        )
    }

    /// Gives every span of what played the reading of its title, artist and album.
    private static func describePlays(_ database: SQLiteDatabase) throws {
        let hashes = Hashes(database: database)
        let spans = try database.query("SELECT id, value FROM span WHERE kind = ?", [SpanRecord.nowPlayingKind]) { ($0.integer(0), $0.text(1)) }
        for (id, value) in spans {
            let described = try describingPlay(value, artwork: nil, in: database, hashes: hashes)
            if described != value { try database.run("UPDATE span SET value = ? WHERE id = ?", described, id) }
        }
    }

    /// The historical format used by the pause migrations. At this point the
    /// checkpoint is two numbers in seconds. An unfinished pause counts only to
    /// the first number. A later launch may discover that it lasted longer.
    private static func pausesAtMigration(_ database: SQLiteDatabase, deviceID: Int64) throws -> [DateInterval] {
        let checkpoint = try database.query("SELECT value FROM property WHERE name = 'activityCheckpoint'") { $0.text(0) }.first
            .flatMap { $0.split(separator: " ").first.flatMap { Double($0) } }
            .map { Date(timeIntervalSince1970: $0) }
        let rows = try database.query(
            """
            SELECT startDate, endDate FROM span WHERE deviceID = ? AND kind = 'unavailable'
                AND identifier = 'activity' AND json_extract(value, '$.reason') = 'paused' ORDER BY startDate
            """, [deviceID]
        ) { ($0.date(0), $0.isNull(1) ? checkpoint : $0.date(1)) }
        var pauses: [DateInterval] = []
        for (start, end) in rows {
            guard let end, end > start else { continue }
            if let last = pauses.last, last.end >= start {
                pauses[pauses.count - 1] = DateInterval(start: last.start, end: max(end, last.end))
            } else {
                pauses.append(DateInterval(start: start, end: end))
            }
        }
        return pauses
    }

    /// Takes out of what the system reported of every device the times recording was paused on
    /// this Mac: the events dated in a pause, and the parts of states within one. A pause the last run
    /// left open ends at the last checkpoint, as the log ends it at the next launch.
    ///
    /// First, a stretch in which the app did not run is a pause when recording was paused
    /// when it began and when it ended: the setting does not change while the app does not
    /// run, and the log began a pause at the launch that ended it.
    private static func cutImportedWhilePaused(_ database: SQLiteDatabase) throws {
        guard let deviceID = try database.query(
            "SELECT id FROM device WHERE identifier = (SELECT identifier FROM temp.thisDevice)", map: { $0.integer(0) }
        ).first else { return }
        let logSpans = "kind = 'unavailable' AND identifier = 'activity' AND deviceID = ?1"
        try database.run(
            """
            UPDATE span SET value = ?2 WHERE \(logSpans) AND json_extract(value, '$.reason') = ?3
                AND EXISTS (
                    SELECT 1 FROM span AS before WHERE \(logSpans) AND json_extract(before.value, '$.reason') = ?4
                        AND before.startDate < span.startDate AND before.endDate = span.startDate
                )
                AND EXISTS (
                    SELECT 1 FROM span AS after WHERE \(logSpans) AND json_extract(after.value, '$.reason') = ?4
                        AND after.startDate = span.endDate
                )
            """,
            deviceID, #"{"reason":"paused"}"#, "notRunning", "paused"
        )
        let pauses = try pausesAtMigration(database, deviceID: deviceID)
        guard let firstPause = pauses.first, let lastPause = pauses.last else { return }
        for pause in pauses {
            try database.run(
                "DELETE FROM event WHERE date >= ? AND date < ? AND source LIKE 'Biome.%'", pause.start, pause.end
            )
        }
        // These entries predate multiple pieces per origin and the earliest
        // predates the index of spans by interval. Read the candidates once.
        let spans = try database.query(
            """
            SELECT id, startDate, endDate, resolution FROM span
            WHERE startDate <= ? AND (endDate IS NULL OR endDate >= ?) AND source LIKE 'Biome.%'
            """, [lastPause.end, firstPause.start]
        ) { ($0.integer(0), $0.date(1), $0.isNull(2) ? nil : $0.date(2) as Date?, $0.double(3)) }
        for (id, start, end, resolution) in spans {
            guard let pieces = pieces(of: (start, end, resolution), outside: pauses) else { continue }
            guard let first = pieces.first else {
                try database.run("DELETE FROM span WHERE id = ?", id)
                continue
            }
            try database.run("UPDATE span SET startDate = ?, endDate = ?, resolution = ? WHERE id = ?", first.start, first.end, first.resolution, id)
            for piece in pieces.dropFirst() {
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    SELECT kind, deviceID, ?, ?, ?, identifier, value, source, ? FROM span WHERE id = ?
                    """,
                    piece.start, piece.end, piece.resolution, UUID.timeOrdered(), id
                )
            }
        }
    }

    /// A previous cut left the first piece with its origin. Match an unclaimed
    /// piece only to a single identical state across the two edges of a pause.
    /// Reading pauses in order also restores a report cut into three or more.
    private static func restorePausedOrigins(_ database: SQLiteDatabase) throws {
        guard let deviceID = try database.query(
            "SELECT id FROM device WHERE identifier = (SELECT identifier FROM temp.thisDevice)", map: { $0.integer(0) }
        ).first else { return }
        for pause in try pausesAtMigration(database, deviceID: deviceID) {
            try database.run(
                """
                WITH pairs AS (
                    SELECT later.id, earlier.id AS previous, COUNT(*) OVER (PARTITION BY later.id) AS predecessors,
                           COUNT(*) OVER (PARTITION BY earlier.id) AS successors
                    FROM span AS later
                    JOIN spanTime AS moment ON moment.startDate <= ?1 AND moment.endDate >= ?1
                    JOIN span AS earlier ON earlier.id = moment.id AND earlier.endDate = ?1
                    WHERE later.startDate = ?2 AND later.source LIKE 'Biome.%'
                        AND earlier.kind = later.kind AND earlier.deviceID = later.deviceID AND earlier.source = later.source
                        AND earlier.identifier IS later.identifier AND earlier.value = later.value
                        AND NOT EXISTS (SELECT 1 FROM importOrigin WHERE spanID = later.id)
                )
                INSERT INTO importOrigin (segmentID, offset, length, spanID, part)
                SELECT segmentID, offset, length, pairs.id, part + 1 FROM pairs JOIN importOrigin ON spanID = pairs.previous
                WHERE predecessors = 1 AND successors = 1
                """,
                pause.start, pause.end
            )
        }
    }

    /// Packs the text of the passages and the layouts of the readings into blocks, in the
    /// order of their rows; the newest, which are less than a block, are the new values.
    /// Tables `passage` and `reading` are made again without the values. A row keeps its
    /// identifier, and `passage` counts on from where the old table was.
    private static func keepValuesInBlocks(_ database: SQLiteDatabase) throws {
        try database.execute(
            """
            CREATE TABLE passageNew (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                hash BLOB NOT NULL
            );
            INSERT INTO passageNew (id, hash) SELECT id, hash FROM passage ORDER BY id;
            DELETE FROM sqlite_sequence WHERE name = 'passageNew';
            INSERT INTO sqlite_sequence (name, seq) SELECT 'passageNew', seq FROM sqlite_sequence WHERE name = 'passage';
            CREATE TABLE readingNew (
                id INTEGER PRIMARY KEY,
                hash BLOB NOT NULL,
                source TEXT NOT NULL,
                descriptionID INTEGER REFERENCES reading(id)
            );
            CREATE TABLE pictureNew (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                hash BLOB NOT NULL
            );
            INSERT INTO pictureNew (id, hash) SELECT id, hash FROM picture ORDER BY id;
            DELETE FROM sqlite_sequence WHERE name = 'pictureNew';
            INSERT INTO sqlite_sequence (name, seq) SELECT 'pictureNew', seq FROM sqlite_sequence WHERE name = 'picture';
            INSERT INTO readingNew (id, hash, source, descriptionID) SELECT id, hash, source, descriptionID FROM reading ORDER BY id;
            CREATE TABLE passageTextBlock (
                firstID INTEGER PRIMARY KEY,
                data BLOB NOT NULL
            );
            CREATE TABLE readingLayoutBlock (
                firstID INTEGER PRIMARY KEY,
                data BLOB NOT NULL
            );
            """
        )
        // The values that are less than a block, kept until the tables they belong in are made.
        var recent: [(column: BlockedColumn, values: [Int64: Data])] = []
        for (column, table) in [(BlockedColumn.passageText, "passage"), (.readingLayout, "reading")] {
            var last: Int64 = .min
            var values: [Int64: Data] = [:]
            var size = 0
            while true {
                let rows = try database.query(
                    "SELECT id, \(column.value) FROM \(table) WHERE id > ? AND \(column.value) IS NOT NULL ORDER BY id LIMIT 1024", [last]
                ) { (identifier: $0.integer(0), value: $0.data(1)) }
                guard let newest = rows.last else { break }
                last = newest.identifier
                for row in rows {
                    values[row.identifier] = row.value
                    size += row.value.count
                    guard size >= ValueBlock.size, let first = values.keys.min() else { continue }
                    try database.run("INSERT INTO \(column.blocks) (firstID, data) VALUES (?, ?)", first, try ValueBlock(values: values).data)
                    (values, size) = ([:], 0)
                }
            }
            recent.append((column, values))
        }
        try database.execute(
            """
            DROP TABLE passage;
            ALTER TABLE passageNew RENAME TO passage;
            DROP TABLE reading;
            ALTER TABLE readingNew RENAME TO reading;
            DROP TABLE picture;
            ALTER TABLE pictureNew RENAME TO picture;
            CREATE INDEX reading_descriptionID ON reading(descriptionID) WHERE descriptionID IS NOT NULL;
            CREATE TABLE passageText (
                id INTEGER PRIMARY KEY REFERENCES passage(id) ON DELETE CASCADE,
                text TEXT NOT NULL
            );
            CREATE TABLE readingLayout (
                id INTEGER PRIMARY KEY REFERENCES reading(id) ON DELETE CASCADE,
                layout BLOB NOT NULL
            );
            """
        )
        for (column, values) in recent {
            for (row, value) in values.sorted(by: { $0.key < $1.key }) {
                try ValueBlocks.insert(value, of: column, row: row, in: database)
            }
        }
        // The rows by hash (`HashIndex`), every row stored in them, in the order of the hashes.
        for table in ["passage", "reading", "picture"] {
            try database.execute(
                """
                CREATE TABLE \(table)Hash (
                    hash BLOB PRIMARY KEY,
                    id INTEGER NOT NULL
                ) WITHOUT ROWID;
                INSERT INTO \(table)Hash (hash, id) SELECT hash, id FROM \(table) ORDER BY hash;
                INSERT INTO property (name, value) SELECT '\(table)HashRow', CAST(COALESCE(MAX(id), 0) AS TEXT) FROM \(table);
                CREATE TRIGGER \(table)_afterDelete AFTER DELETE ON \(table) BEGIN
                    DELETE FROM \(table)Hash WHERE hash = old.hash AND id = old.id;
                END;
                """
            )
        }
    }

    /// Moves the vectors of the pictures from their rows into a store of vectors, and the
    /// stores of the passages' vectors into the folder of their kind. The names of the
    /// files and the values of `state` are written out here, as they are at this version.
    ///
    /// The files are not part of the database's transaction, so each step leaves what a
    /// second run of the entry needs: a folder moved is not found again, and the pictures'
    /// folder is made anew from the rows, which go only when the entry is kept.
    private static func moveVectorsToFoldersByKind(_ database: SQLiteDatabase, location: LibraryLocation) throws {
        let files = FileManager.default
        // The folder of the passages' vectors, as it is named at this version.
        let passageVectorsDirectory = location.vectorsDirectory.appending(path: "Passages", directoryHint: .isDirectory)
        let kinds = [passageVectorsDirectory, location.pictureVectorsDirectory]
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
            try files.createDirectory(at: passageVectorsDirectory, withIntermediateDirectories: true)
            try files.moveItem(at: folder, to: passageVectorsDirectory.appending(path: folder.lastPathComponent))
        }

        try? files.removeItem(at: location.pictureVectorsDirectory)
        let provenance = try database.query("SELECT value FROM property WHERE name = 'pictureProvenance'") { $0.text(0) }.first
        let length = try database.query("SELECT length(vector) FROM picture LIMIT 1") { Int($0.integer(0)) }.first
        if let provenance, let length {
            // A store of half floats, as `VectorStore` wrote one at this version: the rows' bytes
            // as they are, each identifier with a CRC-32 of identifier and vector, and the count.
            let folder = location.pictureVectorsDirectory.appending(path: provenance, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            var vectors = Data()
            var identifiers = Data()
            var count = 0
            var last: Int64 = 0
            while true {
                let rows = try database.query("SELECT id, vector FROM picture WHERE id > ? ORDER BY id LIMIT 4096", [last]) {
                    (identifier: $0.integer(0), vector: $0.data(1))
                }
                guard let newest = rows.last else { break }
                for row in rows where row.vector.count == length {
                    vectors.append(row.vector)
                    let identifier = withUnsafeBytes(of: row.identifier.littleEndian) { Data($0) }
                    var checksum = identifier.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
                    checksum = row.vector.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
                    identifiers.append(identifier)
                    withUnsafeBytes(of: UInt32(truncatingIfNeeded: checksum).littleEndian) { identifiers.append(contentsOf: $0) }
                    identifiers.append(contentsOf: [0, 0, 0, 0])
                    count += 1
                }
                last = newest.identifier
            }
            try vectors.write(to: folder.appending(path: "vectors"))
            try identifiers.write(to: folder.appending(path: "identifiers"))
            try Data(#"{"version":2,"format":"halfFloats","dimension":\#(length / 2),"count":\#(count),"isChanging":false}"#.utf8)
                .write(to: folder.appending(path: "state"), options: .atomic)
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

    /// Gives every reading the document it was read in, and makes the entries.
    ///
    /// Until this version a reading was its text alone, and the frames and spans of several
    /// documents named the same one. A reading that was read in one document becomes the
    /// reading in that document, in place. One that was read in several stays for the first
    /// (for no document, when it was read in none somewhere) and gets a copy for each of the
    /// others, which the frames and spans of that document then name.
    private static func placeReadingsInDocuments(_ database: SQLiteDatabase, location: LibraryLocation) throws {
        // The vectors kept until now are those of passages, under the passages' identifiers:
        // none is the vector of an entry. The name of their folder is written out here, as
        // it was at the version before.
        try? FileManager.default.removeItem(at: location.vectorsDirectory.appending(path: "Passages", directoryHint: .isDirectory))
        // The documents each reading was read in, in the order of their rows; `nil` is none.
        var documents: [Int64: [Int64?]] = [:]
        _ = try database.query(
            """
            SELECT DISTINCT frame.readingID, json_extract(window.value, '$.reading') FROM frame
            LEFT JOIN span AS window ON window.id = frame.windowSpanID WHERE frame.readingID IS NOT NULL ORDER BY 1, 2
            """
        ) { documents[$0.integer(0), default: []].append($0.optionalInteger(1)) }
        // The spans that hold text, each with the document of its app's window in front.
        let spans = try database.query(
            """
            SELECT span.id, json_extract(span.value, '$.reading'), \(frontWindowDescription(ofApp: "json_extract(span.value, '$.bundleID')", at: "span.startDate"))
            FROM span WHERE span.kind != 'window' AND json_extract(span.value, '$.reading') IS NOT NULL ORDER BY span.id
            """
        ) { (id: $0.integer(0), reading: $0.integer(1), description: $0.optionalInteger(2)) }
        for span in spans where documents[span.reading]?.contains(span.description) != true {
            documents[span.reading, default: []].append(span.description)
        }
        var copies: [Int64: [Int64: Int64]] = [:]
        for (readingID, descriptions) in documents.sorted(by: { $0.key < $1.key }) {
            let described = descriptions.compactMap(\.self)
            guard !described.isEmpty else { continue }
            let staysWithoutDocument = described.count < descriptions.count
            // Copies first, while the row still has the hash of its text alone.
            for description in described.dropFirst(staysWithoutDocument ? 0 : 1) {
                let copy = try reading(readingID, under: description, in: database, hashes: nil)
                copies[readingID, default: [:]][description] = copy
                try database.run(
                    """
                    UPDATE frame SET readingID = ?1 WHERE readingID = ?2
                        AND (SELECT json_extract(value, '$.reading') FROM span WHERE id = frame.windowSpanID) = ?3
                    """,
                    copy, readingID, description
                )
            }
            if !staysWithoutDocument, let description = described.first,
               let hash = try database.query("SELECT hash FROM reading WHERE id = ?", [readingID], map: { $0.data(0) }).first {
                try database.run(
                    "UPDATE reading SET descriptionID = ?, hash = ? WHERE id = ?", description, identity(hash, under: description), readingID
                )
            }
        }
        for span in spans {
            guard let description = span.description, let copy = copies[span.reading]?[description] else { continue }
            try database.run("UPDATE span SET value = json_set(value, '$.reading', ?) WHERE id = ?", copy, span.id)
        }
        // The descriptions by themselves, then the passages, in the order of their readings.
        try database.execute(
            """
            INSERT INTO entry (descriptionID)
            SELECT id FROM reading WHERE source = '\(TextReading.Source.window.rawValue)' AND id IN (
                SELECT json_extract(value, '$.reading') FROM span WHERE json_extract(value, '$.reading') IS NOT NULL
            ) ORDER BY id;
            INSERT OR IGNORE INTO entry (passageID, descriptionID)
            SELECT use.passageID, \(descriptionOfUse) FROM readingPassage AS use JOIN reading ON reading.id = use.readingID
            WHERE reading.source != '\(TextReading.Source.window.rawValue)' ORDER BY use.readingID, use.position;
            UPDATE readingPassage AS use SET entryID = \(entryOfUse)
            WHERE (SELECT source FROM reading WHERE id = use.readingID) != '\(TextReading.Source.window.rawValue)';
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
            let readingID = try store(reading, in: database, hashes: nil)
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
            let readingID = try store(TextReading(windowLines: lines), in: database, hashes: nil)
            try database.run(
                "UPDATE span SET value = json_set(json_remove(value, '$.blocks'), '$.reading', ?) WHERE id = ?", readingID, id
            )
        }
    }

    /// Runs the entries of `migrations` that the library has not had, in order, up to the one
    /// named `last`, or to the end. A test of an entry makes a library at the entry before it
    /// this way, so that the entry runs once, on the schema it was written for.
    static func migrate(_ database: SQLiteDatabase, at location: LibraryLocation, through last: String? = nil, device: DeviceIdentity) throws {
        let applied = try appliedMigrations(in: database)
        if try !isRecordingMigrations(database) {
            try database.transaction {
                try database.execute("CREATE TABLE migration (position INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE)")
                for (position, name) in zip(1..., applied) {
                    try database.run("INSERT INTO migration (position, name) VALUES (?, ?)", position, name)
                }
            }
        }
        let target = last.map { name in
            guard let index = migrations.firstIndex(where: { $0.name == name }) else { preconditionFailure("No migration is named \(name).") }
            return index + 1
        } ?? migrations.count
        try database.execute("CREATE TEMP TABLE thisDevice (identifier TEXT NOT NULL, model TEXT NOT NULL)")
        try database.run("INSERT INTO thisDevice (identifier, model) VALUES (?, ?)", device.identifier, device.model)
        defer { try? database.execute("DROP TABLE temp.thisDevice") }
        for (index, migration) in migrations.enumerated().dropFirst(applied.count).prefix(max(target - applied.count, 0)) {
            if migration.rebuildsTables { try database.execute("PRAGMA foreign_keys = OFF") }
            defer { if migration.rebuildsTables { try? database.execute("PRAGMA foreign_keys = ON") } }
            try database.transaction {
                try database.execute(migration.sql)
                try migration.dataMove?(database, location)
                if migration.rebuildsTables, try !database.query("PRAGMA foreign_key_check", map: { _ in true }).isEmpty {
                    throw MigrationError.brokenReferences(migration: migration.name)
                }
                try database.run("INSERT INTO migration (position, name) VALUES (?, ?)", index + 1, migration.name)
                try database.execute("PRAGMA user_version = \(index + 1)")
            }
        }
    }

    /// The names of the entries of `migrations` the library has had, which are this build's
    /// first entries in its order. A library that has had an entry this build does not have,
    /// or had them in another order, was migrated by a newer build or by a build of other
    /// changes: it holds tables and rows in shapes this build does not know, and writing in
    /// its own shapes would damage it. Only reads.
    static func appliedMigrations(in database: SQLiteDatabase) throws -> [String] {
        let known = migrations.map(\.name)
        let version = try database.query("PRAGMA user_version") { Int($0.integer(0)) }.first ?? 0
        let applied: [String]
        if try isRecordingMigrations(database) {
            let rows = try database.query("SELECT position, name FROM migration ORDER BY position") { (Int($0.integer(0)), $0.text(1)) }
            applied = rows.map(\.1)
            // The version counts the entries, which a build from before the names were kept
            // raises without adding a name: then the names are not all the library has had.
            guard rows.enumerated().allSatisfy({ $0.offset + 1 == $0.element.0 }), version == rows.count else {
                throw MigrationError.unknownMigrations(applied.filter { !known.contains($0) } + ["schema version \(version)"])
            }
        } else {
            // A library from before the entries were named: its version counts the entries it
            // has had, in order.
            guard (0...lastNumberedMigration).contains(version) else { throw MigrationError.unknownMigrations(["schema version \(version)"]) }
            applied = Array(known.prefix(version))
        }
        guard applied.elementsEqual(known.prefix(applied.count)) else {
            let unknown = applied.filter { !known.contains($0) }
            throw MigrationError.unknownMigrations(unknown.isEmpty ? applied : unknown)
        }
        return applied
    }

    /// The last entry of builds from before the names were kept, which counted the entries in
    /// `PRAGMA user_version` alone: a library without names has had at most this many.
    private static let lastNumberedMigration = 45

    /// Whether the library keeps the names of the entries it has had (`migration`).
    private static func isRecordingMigrations(_ database: SQLiteDatabase) throws -> Bool {
        try !database.query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'migration'") { _ in true }.isEmpty
    }

    /// How many pages the library has written to its log of writes since it was opened.
    func writtenPageCount() -> Int { database.writtenPageCount }

    /// How many pages the library has asked its cache for since it was opened, and how many
    /// of them were read from the file.
    func readPageCounts() -> (asked: Int, fromFile: Int) { database.readPageCounts }

    // MARK: Committing

    /// When a change is committed.
    private enum Commit {
        /// With the changes that come within `commitInterval` of the first of them, in one
        /// transaction: what the recorder writes all the time. The change can be lost after
        /// the call returned. So only what is safe then is gathered: what the recorders write,
        /// who are told of a loss (`ActivityCommit`), and what is read from a frame and noted in
        /// the frame's own row.
        case gathered
        /// Before the call returns, in a transaction of its own after the changes gathered so
        /// far are committed in theirs, so that a failure undoes nothing else and is thrown to
        /// the caller: every other change. Its caller may go on to the next thing after it.
        case atOnce
    }

    /// What a write can change in a period filter. Unless the writer can narrow
    /// it down, discard the filter. The library sees writes before they commit.
    private enum ScopeChange {
        case any
        case from(Date)
        case frame(Int64)
        case none
    }

    /// Makes one change to the database: all of what `body` writes is kept, or none of it.
    ///
    /// Each commit writes every page it changed to the log of writes, whole, and the pages
    /// the recorder changes are few and the same from one change to the next: the ends of
    /// the tables and of their indexes. So its changes are gathered into one transaction
    /// that is committed `commitInterval` after its first change, which writes each of those
    /// pages once for all of them. Only what the recorders write is gathered
    /// (`Commit.gathered`); every other change is committed when this returns. The library
    /// reads through the same connection and sees every change at once, committed or not.
    private func change<T>(
        commit: Commit = .atOnce, checkpointIfDue: Bool = true, importing revision: Int? = nil, scope: ScopeChange = .any, _ body: () throws -> T
    ) throws -> T {
        // What changes the library reads all of it, whoever's call led to the change.
        guard Self.hiddenApps == nil else {
            return try Self.$hiddenApps.withValue(nil) { try change(commit: commit, importing: revision, scope: scope, body) }
        }
        // A callback that outlives shutdown, such as a catalog lookup,
        // must not write after another copy can have the library.
        guard !isClosed else { throw LibraryClosedError() }
        // A part of another change is committed with it.
        let isPart = isChanging
        // When this fails the change is not made: it can refer to rows that are gone.
        if commit == .atOnce, !isPart { try self.commit(checkpointIfDue: false) }
        if let filter = periodFilter {
            switch scope {
            case .any: periodFilter = nil
            case .from(let date):
                if date.timeIntervalSince1970 <= filter.period.end.timeIntervalSince1970 { periodFilter = nil }
            case .frame(let id):
                if filter.frames.contains(id) { periodFilter = nil }
            case .none: break
            }
        }
        let began = database.isAutocommit
        if began {
            try database.run("BEGIN IMMEDIATE")
        }
        isChanging = true
        defer { isChanging = isPart }
        let result: T
        do {
            try database.run("SAVEPOINT change")
            result = try body()
            if let revision {
                try importRevision.commit(revision) { try database.run("RELEASE change") }
            } else {
                try database.run("RELEASE change")
            }
        } catch {
            defer { forgetStoredRows() }
            // SQLITE_FULL and RAISE(ROLLBACK) can end the entire transaction. A
            // savepoint outside BEGIN would commit the next change on RELEASE.
            if database.isAutocommit || began {
                try database.rollBack(because: error)
            } else {
                do {
                    try database.run("ROLLBACK TO change")
                    if vectorsWithoutPicture == .whenUndone { vectorsWithoutPicture = .some }
                    try database.run("RELEASE change")
                } catch {
                    try database.rollBack(because: error)
                    throw error
                }
            }
            throw error
        }
        guard !isPart else { return result }
        if commit == .atOnce {
            try self.commit(checkpointIfDue: checkpointIfDue)
        } else if gathered == nil {
            gathered = ActivityCommit()
            commitLater()
        }
        return result
    }

    private func commitLater() {
        guard let commitInterval else { return }
        commitTask = Task { [weak self] in
            guard (try? await Task.sleep(for: commitInterval)) != nil else { return }
            // What wrote the changes is told of a failure.
            try? await self?.commit()
        }
    }

    /// Every end of a transaction that undoes it comes here from the connection, before
    /// another can begin. No statement may run.
    private func changesWereUndone(by error: any Error) {
        commitTask?.cancel()
        commitTask = nil
        forgetStoredRows()
        if vectorsWithoutPicture == .whenUndone { vectorsWithoutPicture = .some }
        replacedPictures.uncommitted = []
        // Those whose pictures were undone have their former ones again.
        noteFramesGivenPictures(framesGivenPictures.last)
        guard let lost = gathered else { return }
        gathered = nil
        logger.error("The changes gathered are lost: \(String(describing: error))")
        lost.end(undoneBy: error)
    }

    /// Commits the changes gathered so far. After it, nothing the library was given is lost
    /// when the app stops without notice.
    func commit(checkpointIfDue: Bool = true) throws {
        guard Self.hiddenApps == nil else { return try Self.$hiddenApps.withValue(nil) { try commit(checkpointIfDue: checkpointIfDue) } }
        guard !database.isAutocommit else { return }
        commitTask?.cancel()
        commitTask = nil
        do {
            try keepUp()
            try database.run("COMMIT")
        } catch {
            defer {
                // The changes are still there when they could not even be undone.
                if gathered != nil { commitLater() }
            }
            try database.rollBack(because: error)
            throw error
        }
        if vectorsWithoutPicture == .whenUndone { vectorsWithoutPicture = .none }
        replacedPictures = ([], replacedPictures.committed.union(replacedPictures.uncommitted))
        let committed = gathered
        gathered = nil
        committed?.end()
        lastSaved = .now
        removeDetachedReadings()
        if checkpointIfDue && database.logPageCount >= Self.checkpointPageCount {
            // COMMIT has already succeeded. A maintenance failure cannot roll it back.
            do { try database.checkpoint() }
            catch { logger.error("Could not checkpoint the library: \(String(describing: error))") }
        }
        // The pictures' vectors are written as they come and not waited for (`close`); the
        // space the file system set aside for them to grow into goes back with each commit.
        pictureVectors?.giveBackSetAsideSpace()
        if replacedPictures.committed.count >= Self.replacedPicturesRemovedTogether, let pictureVectors {
            // When this fails they stay noted, and the next commit tries again.
            do {
                try removeForGood(replacedPictures.committed, from: pictureVectors)
                replacedPictures.committed = []
            } catch { logger.error("Could not remove the vectors of replaced pictures: \(String(describing: error))") }
        }
    }

    /// Packs the new values that hold a block's worth and moves the hashes that are due,
    /// with the changes, in their transaction. The rows read the same before it and after,
    /// so when it fails it is undone alone and the changes are committed without it; the
    /// next commit does it again.
    private func keepUp() throws {
        try database.run("SAVEPOINT upkeep")
        do {
            try blocks.pack(.passageText)
            try blocks.pack(.readingLayout)
            for index in hashes.all { try index.moveIfDue() }
            try entryUses.moveIfDue()
            try database.run("RELEASE upkeep")
        } catch {
            forgetStoredRows()
            guard !database.isAutocommit else { throw error }
            try database.run("ROLLBACK TO upkeep")
            try database.run("RELEASE upkeep")
            logger.fault("Could not pack the new values or move the hashes: \(String(describing: error))")
        }
    }

    /// Forgets what is held in memory of the blocks and of the rows by hash, after the
    /// changes it was read from were undone.
    private func forgetStoredRows() {
        periodFilter = nil
        recordingChanged()
        soundReach = nil
        blocks.forgetAll()
        hashes.all.forEach { $0.forget() }
        entryUses.forget()
        permittedRows.forget()
        permittedText = nil
    }

    /// Closes the library: commits the changes gathered, brings the vectors of the pictures to
    /// the disk, closes the word index and gives the folder up, so that a library opened next
    /// on the folder finds everything written and the folder free. The library is not used
    /// after. The folder is given up even when the commit fails. A library released without
    /// being closed keeps what it gathered uncommitted, as when the app stops without notice.
    ///
    /// While the app runs the vectors are written and not waited for: bringing them to the
    /// disk stops the library for tens of milliseconds, and vectors that a failure of power
    /// loses are found missing when the library is next opened (`reconcilePictureVectors`)
    /// and made again.
    func close() async throws {
        isClosed = true
        defer { lock.release() }
        // The word index may have to wait for a merge, and what was recorded does not wait
        // with it.
        let committed = Result { try commit() }
        await wordIndex.close()
        try committed.get()
        try commit()
        try pictureVectors?.synchronize()
    }

    // MARK: Writing

    func identifierSeeds() throws -> IdentifierSeeds {
        func maximum(_ table: String) throws -> Int64 {
            try database.query("SELECT COALESCE(MAX(id), 0) FROM \(table)") { $0.integer(0) }.first ?? 0
        }
        return try IdentifierSeeds(chunk: maximum("chunk"), frame: maximum("frame"))
    }

    func insert(_ chunk: ChunkRecord) throws {
        // The chunk's file is made next. Its row is committed and on the disk first, so that a
        // file is never without the row by which it is found again after the app or the Mac
        // stopped without notice.
        try change {
            try database.run(
                "INSERT INTO chunk (id, relativePath, displayID, width, height, startDate, scale) VALUES (?, ?, ?, ?, ?, ?, ?)",
                chunk.id, chunk.relativePath, Int64(chunk.displayID), chunk.width, chunk.height, chunk.startDate, chunk.scale
            )
        }
        makeRowOfNewFileDurable()
    }

    /// The movie of a chunk is written to its end. Its frames can be read once the chunk is
    /// sealed, which is done now or, when that fails, by a later `sealFinishedChunks()`.
    /// - Parameter content: What the movie holds; `nil` when its writer failed and cannot say.
    func finish(_ chunk: ChunkRecord, holding content: (frameCount: Int, byteCount: Int64)?) async {
        waitingChunks.withLock {
            $0.chunks[chunk.id] = WaitingChunks.Chunk(startDate: chunk.startDate, relativePath: chunk.relativePath, content: content)
        }
        await sealFinishedChunks()
    }

    /// Seals the chunks that wait for it, also from earlier runs. One that could not be sealed
    /// is not tried again for `retryInterval`, however many ask.
    func sealFinishedChunks() async {
        while let sealing { await sealing.value }
        guard waitingChunks.withLock({ $0.canBeTried }) else { return }
        let attempt = Task {
            await trySealingChunks()
            sealing = nil
        }
        sealing = attempt
        await attempt.value
    }

    private func trySealingChunks() async {
        // Those that failed least often come first, so that none keeps the others waiting.
        let due = waitingChunks.withLock { $0.chunks }.filter(\.value.canBeTried)
            .sorted { ($0.value.failureCount, $0.value.startDate) < ($1.value.failureCount, $1.value.startDate) }
        for (id, chunk) in due {
            do {
                var content = chunk.content
                if content == nil {
                    // Without a row to name one, nothing can show what the movie holds.
                    let hasFrames = try !database.query("SELECT 1 FROM frame WHERE chunkID = ? LIMIT 1", [id]) { $0.integer(0) }.isEmpty
                    var measured: (frameCount: Int, byteCount: Int64) = (0, 0)
                    if hasFrames {
                        do { measured = try await ChunkRecovery.measure(location.chunkURL(relativePath: chunk.relativePath)) }
                        catch {
                            couldNotMeasure(chunk: id, error)
                            continue
                        }
                    }
                    waitingChunks.withLock { $0.chunks[id]?.content = measured }
                    content = measured
                }
                // Everything can have been deleted while the movie was read.
                guard var content, waitingChunks.withLock({ $0.chunks[id] != nil }) else { continue }
                if let kept = try framesToKeep(inChunk: id, holding: content.frameCount) {
                    do { content = try await removePicturesWithoutRow(fromChunk: id, at: chunk.relativePath, holding: content.frameCount, keeping: kept) }
                    // A full disk is not the movie's fault, nor is the database's or an encoder's that is stuck.
                    catch where !(error is VideoEncoders.NotAnswering || error is SQLiteError || error is LibraryClosedError || error is ChunkChangedError) && StorageFailure(error) == nil {
                        couldNotMeasure(chunk: id, error)
                        continue
                    }
                }
                try sealChunk(id: id, frameCount: content.frameCount, byteCount: content.byteCount)
            } catch {
                logger.error("Could not seal chunk \(id): \(String(describing: error))")
                let stopsEveryChange = Self.stopsEveryChange(error)
                waitingChunks.withLock { waiting in
                    waiting.chunks[id]?.failure = error
                    waiting.chunks[id]?.failureCount += 1
                    for other in stopsEveryChange ? Array(waiting.chunks.keys) : [id] {
                        waiting.chunks[other]?.retryDate = .now + retryInterval
                    }
                }
                if stopsEveryChange { return }
            }
        }
    }

    /// The frames that a finished movie of `frameCount` pictures keeps, when it also holds
    /// pictures that no row names; `nil` when it holds none of those.
    private func framesToKeep(inChunk id: Int64, holding frameCount: Int) throws -> [FrameInChunk]? {
        let kept = try database.query(
            "SELECT id, chunkIndex FROM frame WHERE chunkID = ? AND chunkIndex < ? ORDER BY chunkIndex", [id, frameCount]
        ) { FrameInChunk(id: $0.integer(0), index: Int($0.integer(1))) }
        return kept.count == frameCount ? nil : kept
    }

    /// Writes the movie of a finished chunk again without the pictures that no row names. They
    /// are there when the app stopped, or a change was undone, between the movie's write and
    /// the commit of their rows. Nothing could show them, and no deletion would find them.
    /// - Returns: What the new movie holds.
    private func removePicturesWithoutRow(
        fromChunk id: Int64, at relativePath: String, holding frameCount: Int, keeping kept: [FrameInChunk]
    ) async throws -> (frameCount: Int, byteCount: Int64) {
        // Sealed with none, the movie goes with its row.
        guard !kept.isEmpty else { return (0, 0) }
        guard let (width, height) = try database.query(
            "SELECT width, height FROM chunk WHERE id = ?", [id], map: { (Int($0.integer(0)), Int($0.integer(1))) }
        ).first else { throw ChunkChangedError() }
        let written = try await rewriteMovie(ofChunk: id, at: relativePath, width: width, height: height, keeping: kept) {
            guard try framesToKeep(inChunk: id, holding: frameCount) == kept else { throw ChunkChangedError() }
            // Rows of pictures that did not reach the disk.
            try database.run("DELETE FROM frame WHERE chunkID = ? AND chunkIndex >= ?", id, frameCount)
            if database.changedRowCount > 0 {
                permittedRows.recordsWereDeleted()
                try noteOrphanedRows()
            }
        }
        waitingChunks.withLock {
            $0.chunks[id]?.relativePath = written.relativePath
            $0.chunks[id]?.content = (kept.count, written.byteCount)
        }
        logger.notice("Removed \(frameCount - kept.count) pictures without a row from chunk \(id).")
        // The chunk's row names the new movie already. An old one that stays is removed later.
        removeJustListed()
        return (kept.count, written.byteCount)
    }

    private func couldNotMeasure(chunk id: Int64, _ error: any Error) {
        let isSetAside = waitingChunks.withLock { waiting in
            guard waiting.chunks[id]?.couldNotBeMeasured(error, at: .now, lastSaved: lastSaved, pause: retryInterval) == true else { return false }
            waiting.chunks[id] = nil
            waiting.setAside.insert(id)
            return true
        }
        logger.error("\(isSetAside ? "Set aside chunk" : "Could not measure chunk", privacy: .public) \(id): \(String(describing: error))")
    }

    /// The chunks set aside, as a JSON array.
    private var chunksSetAside: String { Self.jsonArray(Array(waitingChunks.withLock { $0.setAside })) }

    /// Whether the database can take no change now, whatever the change is.
    private static func stopsEveryChange(_ error: any Error) -> Bool {
        if error is LibraryClosedError { return true }
        guard let code = (error as? SQLiteError)?.code else { return false }
        return [SQLITE_BUSY, SQLITE_READONLY, SQLITE_IOERR, SQLITE_FULL, SQLITE_CANTOPEN, SQLITE_NOTADB].contains(code & 0xFF)
    }

    /// Marks a chunk as finished and readable. Frame rows beyond what the file actually
    /// holds are dropped, so every remaining frame row is guaranteed to have an image.
    func sealChunk(id: Int64, frameCount: Int, byteCount: Int64) throws {
        try change {
            if let first = try database.query(
                "SELECT startDate FROM chunk WHERE id = ?", [id], map: { $0.date(0) }
            ).first { recordingChanged(from: first, pictures: true) }
            let trimmed = try database.query(
                "DELETE FROM frame WHERE chunkID = ? AND chunkIndex >= ? RETURNING id", [id, frameCount], map: { $0.integer(0) }
            )
            if !trimmed.isEmpty { try noteOrphanedRows() }
            if frameCount == 0 {
                // A file that holds no frame goes with its row.
                if let path = try database.query("SELECT relativePath FROM chunk WHERE id = ?", [id], map: { $0.text(0) }).first {
                    try noteRemoval(ofFileAt: location.pathInLibrary(ofChunk: path))
                }
                try database.run("DELETE FROM chunk WHERE id = ?", id)
            } else {
                try database.run(
                    "UPDATE chunk SET frameCount = ?, byteCount = ?, isSealed = 1 WHERE id = ?", frameCount, byteCount, id
                )
            }
        }
        waitingChunks.withLock { $0.chunks[id] = nil }
        if frameCount == 0 {
            removeJustListed()
        }
    }

    /// A frame and an uncommitted window share this connection. A rollback between
    /// the observation and this call may have let another window reuse the same row ID.
    /// The returned transaction reports any later rollback of the frame itself.
    @discardableResult
    func insert(_ frame: FrameRecord, observedUnder commit: ActivityCommit? = nil) throws -> ActivityCommit {
        guard commit?.outcome != .rolledBack else { throw ActivityWriteLost() }
        try change(commit: .gathered, scope: .from(frame.date)) {
            try database.run(
                "INSERT INTO frame (id, date, chunkID, chunkIndex, windowSpanID) VALUES (?, ?, ?, ?, ?)",
                frame.id, frame.date, frame.chunkID, frame.chunkIndex, frame.windowSpanID
            )
        }
        guard let gathered else { throw ActivityWriteLost() }
        return gathered
    }

    /// Gives every window span the reading of its description, and takes the window's title
    /// out of the readings of recognized text, where it was kept before.
    private static func moveTitlesToWindowDescriptions(_ database: SQLiteDatabase) throws {
        let spans = try database.query("SELECT id, value FROM span WHERE kind = ?", [SpanRecord.windowKind]) { ($0.integer(0), $0.text(1)) }
        for (id, value) in spans {
            let described = try describing(value, in: database, hashes: nil)
            if described != value { try database.run("UPDATE span SET value = ? WHERE id = ?", described, id) }
        }
        let titled = try database.query(
            "SELECT DISTINCT readingID FROM readingPassage JOIN reading ON reading.id = readingID WHERE part = ? AND source = ?",
            [TextReading.Part.title.rawValue, TextReading.Source.recognition.rawValue]
        ) { $0.integer(0) }
        for id in titled {
            guard var reading = try reading(id: id, in: database, inBlocks: false) else { continue }
            reading = TextReading(source: reading.source, passages: reading.passages.filter { $0.part != .title }, layout: reading.layout)
            let untitled = try store(reading, in: database, hashes: nil)
            try database.run("UPDATE frame SET readingID = ? WHERE readingID = ?", untitled, id)
            try database.run("DELETE FROM reading WHERE id = ?", id)
        }
        try database.run("DELETE FROM passage WHERE id NOT IN (SELECT passageID FROM readingPassage)")
    }

    /// The value of a window span with the reading of the window's description stored and
    /// named in it. A value that is not a window's is returned as it is.
    private static func describing(_ value: String, in database: SQLiteDatabase, hashes: Hashes?) throws -> String {
        guard var window = try? JSONDecoder().decode(WindowValue.self, from: Data(value.utf8)) else { return value }
        window.reading = try window.descriptionReading.map { try store($0, in: database, hashes: hashes) }
        return StateReading.encoded(window)
    }

    /// The value of a span of what played with the reading of its title, artist and album
    /// stored and named in it, and its picture kept, once for every span that shows it. A
    /// value that is not of what played is returned as it is.
    private static func describingPlay(_ value: String, artwork: Artwork?, in database: SQLiteDatabase, hashes: Hashes) throws -> String {
        guard var playing = try? JSONDecoder().decode(NowPlayingValue.self, from: Data(value.utf8)) else { return value }
        if let artwork {
            try database.run("INSERT OR IGNORE INTO artwork (name, data, type) VALUES (?, ?, ?)", artwork.name, artwork.data, artwork.type)
            playing.artwork = artwork.name
        }
        if let reading = playing.descriptionReading {
            let id = try store(reading, in: database, hashes: hashes)
            try makeEntries(ofReading: id, in: database)
            playing.reading = id
        }
        return StateReading.encoded(playing)
    }

    /// The picture of what played that a span's value names; `nil` when it is not kept.
    func artwork(named name: String) throws -> Artwork? {
        try database.query("SELECT data, type FROM artwork WHERE name = ?", [name]) { Artwork(data: $0.data(0), type: $0.optionalText(1)) }.first
    }

    /// Stores a reading, it and each of its passages once, and returns its row.
    /// - Parameter description: The row of the description of the window the text was read
    ///   in; `nil` for text read in no document, and for a description itself.
    /// - Parameter hashes: `nil` at a schema from before values were kept in blocks, where
    ///   a passage's text and a reading's layout are in their rows and the tables find
    ///   their rows by hash themselves.
    private static func store(
        _ reading: TextReading, under description: Int64? = nil, in database: SQLiteDatabase, hashes: Hashes?
    ) throws -> Int64 {
        var passageIDs: [Int64] = []
        var uses: [(part: Int64, hash: Data)] = []
        for passage in reading.passages {
            let hash = passage.hash
            if let hashes {
                if let id = try hashes.passages.row(withHash: hash) {
                    passageIDs.append(id)
                } else {
                    try database.run("INSERT INTO passage (hash) VALUES (?)", hash)
                    let id = database.lastInsertedRowID
                    try hashes.passages.add(row: id, hash: hash)
                    try ValueBlocks.insert(Data(passage.text.utf8), of: .passageText, row: id, in: database)
                    passageIDs.append(id)
                }
            } else {
                try database.run("INSERT OR IGNORE INTO passage (hash, text) VALUES (?, ?)", hash, passage.text)
                passageIDs.append(try database.query("SELECT id FROM passage WHERE hash = ?", [hash]) { $0.integer(0) }.first ?? 0)
            }
            uses.append((passage.part.rawValue, hash))
        }
        var hash = identity(source: reading.source.rawValue, uses: uses, layout: reading.layout)
        if let description { hash = identity(hash, under: description) }
        let id: Int64
        if let hashes {
            if let id = try hashes.readings.row(withHash: hash) { return id }
            try database.run("INSERT INTO reading (hash, source) VALUES (?, ?)", hash, reading.source.rawValue)
            id = database.lastInsertedRowID
            try hashes.readings.add(row: id, hash: hash)
            if let layout = reading.layout { try ValueBlocks.insert(layout, of: .readingLayout, row: id, in: database) }
        } else {
            if let id = try database.query("SELECT id FROM reading WHERE hash = ?", [hash], map: { $0.integer(0) }).first { return id }
            try database.run("INSERT INTO reading (hash, source, layout) VALUES (?, ?, ?)", hash, reading.source.rawValue, reading.layout)
            id = database.lastInsertedRowID
        }
        // Apart from the row's other values: the migrations that store text at a schema
        // without documents store it without one.
        if let description { try database.run("UPDATE reading SET descriptionID = ? WHERE id = ?", description, id) }
        for (position, passage) in reading.passages.enumerated() {
            try database.run(
                "INSERT INTO readingPassage (readingID, position, passageID, part) VALUES (?, ?, ?, ?)",
                id, position, passageIDs[position], passage.part.rawValue
            )
        }
        return id
    }

    /// What names a text in the library, which keeps each reading once: the first 16 bytes
    /// of the SHA-256 of its source, the part and hash of each of its passages, and its layout.
    private static func identity(source: String, uses: [(part: Int64, hash: Data)], layout: Data?) -> Data {
        var identity = SHA256()
        identity.update(data: Data(source.utf8))
        for use in uses { identity.update(data: [UInt8(use.part)] + use.hash) }
        identity.update(data: layout ?? Data())
        return Data(identity.finalize().prefix(16))
    }

    /// What names a reading in a document: the first 16 bytes of the SHA-256 of what names
    /// its text and of the row of the document's description. A reading in no document is
    /// named by its text alone.
    private static func identity(_ textIdentity: Data, under description: Int64) -> Data {
        var identity = SHA256()
        identity.update(data: textIdentity)
        withUnsafeBytes(of: description.littleEndian) { identity.update(bufferPointer: $0) }
        return Data(identity.finalize().prefix(16))
    }

    /// The reading that holds the text of a stored reading in another document (in none,
    /// for `nil`), made when it is missing. The stored reading stays as it is.
    /// - Parameter hashes: `nil` at a schema from before values were kept in blocks.
    private static func reading(
        _ readingID: Int64, under description: Int64?, in database: SQLiteDatabase, hashes: Hashes?
    ) throws -> Int64 {
        guard let (source, layout, current) = try database.query(
            "SELECT source, \(layout(of: "reading", inBlocks: hashes != nil)), descriptionID FROM reading WHERE id = ?", [readingID],
            map: { ($0.text(0), $0.isNull(1) ? nil : $0.data(1), $0.optionalInteger(2)) }
        ).first, current != description else { return readingID }
        let uses = try database.query(
            """
            SELECT use.part, passage.hash FROM readingPassage AS use JOIN passage ON passage.id = use.passageID
            WHERE use.readingID = ? ORDER BY use.position
            """,
            [readingID]
        ) { (part: $0.integer(0), hash: $0.data(1)) }
        var hash = identity(source: source, uses: uses, layout: layout)
        if let description { hash = identity(hash, under: description) }
        let id: Int64
        if let hashes {
            if let id = try hashes.readings.row(withHash: hash) { return id }
            try database.run("INSERT INTO reading (hash, source, descriptionID) VALUES (?, ?, ?)", hash, source, description)
            id = database.lastInsertedRowID
            try hashes.readings.add(row: id, hash: hash)
            if let layout { try ValueBlocks.insert(layout, of: .readingLayout, row: id, in: database) }
        } else {
            if let id = try database.query("SELECT id FROM reading WHERE hash = ?", [hash], map: { $0.integer(0) }).first { return id }
            try database.run("INSERT INTO reading (hash, source, layout, descriptionID) VALUES (?, ?, ?, ?)", hash, source, layout, description)
            id = database.lastInsertedRowID
        }
        try database.run(
            """
            INSERT INTO readingPassage (readingID, position, passageID, part)
            SELECT ?, position, passageID, part FROM readingPassage WHERE readingID = ?
            """,
            id, readingID
        )
        return id
    }

    /// The document a use of a passage stands in, in SQL over the rows `use` and `reading`:
    /// the reading's document for a passage of the window in front, none for text behind
    /// or beside that window and for speech.
    private static let descriptionOfUse = "CASE WHEN use.part = \(TextReading.Part.frontWindow.rawValue) THEN reading.descriptionID END"

    /// The entry of a use of a passage, in SQL over the row `use`.
    private static let entryOfUse = """
        (SELECT entry.id FROM entry, reading WHERE reading.id = use.readingID AND entry.passageID = use.passageID
            AND COALESCE(entry.descriptionID, 0) = COALESCE(\(descriptionOfUse), 0))
        """

    /// The row of the description of the window of an app that was in front at a time, in SQL.
    private static func frontWindowDescription(ofApp bundleID: String, at date: String) -> String {
        """
        (SELECT json_extract(inFront.value, '$.reading') FROM span AS inFront
         WHERE inFront.kind = 'window' AND json_extract(inFront.value, '$.bundleID') = \(bundleID)
            AND json_extract(inFront.value, '$.isFront') = 1 AND inFront.startDate <= \(date)
            AND (inFront.endDate IS NULL OR inFront.endDate > \(date))
         ORDER BY inFront.startDate DESC, inFront.id DESC LIMIT 1)
        """
    }

    /// Makes the entries of a reading that a frame or a span shows from now on: each of its
    /// passages in the reading's document. Every entry is made here, in the transaction
    /// that makes it visible, except a description by itself (`insert(_:text:)`).
    private static func makeEntries(ofReading readingID: Int64, in database: SQLiteDatabase) throws {
        try database.run(
            """
            INSERT OR IGNORE INTO entry (passageID, descriptionID)
            SELECT use.passageID, \(descriptionOfUse) FROM readingPassage AS use JOIN reading ON reading.id = use.readingID
            WHERE use.readingID = ? AND use.entryID IS NULL ORDER BY use.position
            """,
            readingID
        )
        try database.run("UPDATE readingPassage AS use SET entryID = \(entryOfUse) WHERE use.readingID = ? AND use.entryID IS NULL", readingID)
    }

    /// The row of the description of the window a frame was taken of, when it has one.
    private static func description(ofFrame frameID: Int64, in database: SQLiteDatabase) throws -> Int64? {
        try database.query(
            "SELECT json_extract(window.value, '$.reading') FROM frame JOIN span AS window ON window.id = frame.windowSpanID WHERE frame.id = ?",
            [frameID], map: { $0.optionalInteger(0) }
        ).first ?? nil
    }

    /// A stored reading, or `nil` when it is gone.
    func reading(id: Int64) throws -> TextReading? {
        try Self.reading(id: id, in: database)
    }

    /// The layout of a reading, in SQL. Only recognized text has one, so no other reading
    /// is looked for among the layouts.
    /// - Parameter inBlocks: `false` at a schema from before values were kept in blocks.
    private static func layout(of reading: String, inBlocks: Bool = true) -> String {
        guard inBlocks else { return "\(reading).layout" }
        return "CASE WHEN \(reading).source = '\(TextReading.Source.recognition.rawValue)' THEN \(BlockedColumn.readingLayout.value(of: "\(reading).id")) END"
    }

    /// - Parameter inBlocks: `false` at a schema from before values were kept in blocks.
    private static func reading(id: Int64, in database: SQLiteDatabase, inBlocks: Bool = true) throws -> TextReading? {
        guard let (source, layout) = try database.query(
            "SELECT source, \(layout(of: "reading", inBlocks: inBlocks)) FROM reading WHERE id = ?", [id],
            map: { (TextReading.Source(rawValue: $0.text(0)), $0.isNull(1) ? nil : $0.data(1)) }
        ).first, let source else { return nil }
        let passages = try database.query(
            """
            SELECT use.part, \(inBlocks ? BlockedColumn.passageText.value(of: "use.passageID") : "passage.text")
            FROM readingPassage AS use\(inBlocks ? "" : " JOIN passage ON passage.id = use.passageID")
            WHERE use.readingID = ? ORDER BY use.position
            """,
            [id]
        ) { TextReading.Passage(part: TextReading.Part(rawValue: $0.integer(0)) ?? .elsewhere, text: $0.text(1)) }
        return TextReading(source: source, passages: passages, layout: layout)
    }

    /// Attaches the text recognized in a frame to it, and returns the reading's row; `nil`
    /// when the frame was deleted while it was read, which leaves the text unstored.
    @discardableResult
    func setReading(_ reading: TextReading, forFrame frameID: Int64) throws -> Int64? {
        try change(commit: .gathered, scope: .frame(frameID)) {
            guard try frameExists(frameID) else { return nil }
            let id = try Self.store(reading, under: try Self.description(ofFrame: frameID, in: database), in: database, hashes: hashes)
            try show(readingID: id, inFrame: frameID)
            return id
        }
    }

    /// Whether a frame is in the library. Text read from a frame that was deleted while it was
    /// read is not stored: nothing would name it, and it would be the text of what the user
    /// deleted.
    private func frameExists(_ frameID: Int64) throws -> Bool {
        try !database.query("SELECT 1 FROM frame WHERE id = ?", [frameID]) { $0.integer(0) }.isEmpty
    }

    private func show(readingID: Int64?, inFrame frameID: Int64) throws {
        if let readingID { try Self.makeEntries(ofReading: readingID, in: database) }
        let former = try database.query("SELECT readingID FROM frame WHERE id = ?", [frameID]) { $0.optionalInteger(0) }.first ?? nil
        try database.run(
            // A frame read is no longer counted as tried. Its text is that of the reader the
            // library is prepared for, the one that reads frames now (`prepareText(for:)`).
            """
            UPDATE frame SET readingID = ?, textState = ?, textTries = 0, textReaderID = (
                SELECT textReader.id FROM property JOIN textReader ON textReader.provenance = property.value
                WHERE property.name = 'textProvenance'
            ) WHERE id = ?
            """,
            readingID, TextState.read.rawValue, frameID
        )
        if !needsTextRecovery, let former, former != readingID { replacedReadings.insert(former) }
    }

    /// Notes that a frame was read and has no text: text it showed before goes.
    func setNoText(forFrame frameID: Int64) throws {
        try change(commit: .gathered, scope: .frame(frameID)) { try show(readingID: nil, inFrame: frameID) }
    }

    /// Notes that reading a frame was given up, or that it cannot be read. Text it showed
    /// before stays: it is the best there is of the frame. A reading that did not finish is
    /// counted as one more try; a frame read is no longer counted as tried.
    func setTextState(_ state: TextState, forFrame frameID: Int64) throws {
        let tries = switch state {
        case .unfinished: "textTries + 1"
        case .read: "0"
        case .notRead, .unreadable: "textTries"
        }
        try change(commit: .gathered) { try database.run("UPDATE frame SET textState = ?, textTries = \(tries) WHERE id = ?", state.rawValue, frameID) }
    }

    /// Notes the text state of frames that were looked up in the chunk file at
    /// `chunkRelativePath` and decoded from it. A frame whose chunk was written again since is
    /// in another file (`deleteRecordings(ofApps:)`) and keeps its state.
    func setTextState(_ state: TextState, forFrames frameIDs: [Int64], readFrom chunkRelativePath: String) throws {
        try change(commit: .gathered) {
            try database.run(
                "UPDATE frame SET textState = ? WHERE id IN (SELECT value FROM json_each(?)) AND \(Self.isInChunkFile("?"))",
                state.rawValue, Self.jsonArray(frameIDs), chunkRelativePath
            )
        }
    }

    /// The SQL that holds when a row of `frame` is in the chunk whose file is `path`.
    private static func isInChunkFile(_ path: String) -> String {
        "(SELECT relativePath FROM chunk WHERE chunk.id = frame.chunkID) = \(path)"
    }

    /// Finish a batch before the next search. Detached entries could otherwise
    /// take places in the ranked results until the next background indexing pass.
    func deleteReplacedText() async throws {
        await recoverReplacedText(atLaunch: false)
        if !isClosed, !replacedReadings.isEmpty { try commit() }
    }

    /// Cleanup can run out of disk space and roll back even an outer transaction.
    /// Commit captures first, then remove the values they replaced.
    private func removeDetachedReadings() {
        guard !replacedReadings.isEmpty else { return }
        let removalsBeforeCleanup = entryRemovalCount
        defer { replacedReadings.removeAll() }
        do {
            try database.transaction { try deleteOrphanedText(replacing: replacedReadings) }
        } catch {
            needsTextRecovery = true
            entryRemovalCount = removalsBeforeCleanup
            forgetStoredRows()
            logger.fault("Could not delete replaced text: \(String(describing: error))")
        }
    }

    /// A quit between the capture and cleanup commits leaves the former readings
    /// themselves as the record of work to retry. Check a page of IDs at a time in
    /// the first background indexing pass. Deletion checks the references again.
    func recoverReplacedText(atLaunch: Bool) async {
        // A capture can roll back after a page deferred its IDs to that
        // transaction. Drain them even if there is no new write to commit.
        defer {
            if !isClosed, !replacedReadings.isEmpty, database.isAutocommit { removeDetachedReadings() }
        }
        guard !isClosed, atLaunch || needsTextRecovery else { return }
        needsTextRecovery = false
        do {
            let last = try database.query("SELECT MAX(id) FROM reading") { $0.integer(0) }.first ?? 0
            var cursor: Int64 = 0
            while !isClosed, !needsTextRecovery, cursor < last {
                if Task.isCancelled {
                    needsTextRecovery = true
                    return
                }
                // Page by row count so even a large gap in identifiers costs one seek.
                let end = try database.query(
                    "SELECT id FROM reading WHERE id > ? AND id <= ? ORDER BY id LIMIT 1 OFFSET 511", [cursor, last]
                ) { $0.integer(0) }.first ?? last
                let detached = try database.query(
                    "SELECT id FROM reading WHERE id > ? AND id <= ? AND \(Self.detachedReading)", [cursor, end]
                ) { $0.integer(0) }
                replacedReadings.formUnion(detached)
                // An open capture transaction does this itself after commit.
                if database.isAutocommit { removeDetachedReadings() }
                cursor = end
                await Task.yield()
            }
        } catch {
            needsTextRecovery = true
            logger.error("Could not check for replaced text: \(String(describing: error))")
        }
    }

    /// Makes the stored text of frames that which `provenance` reads: every frame that was
    /// read waits to be read again. Its text, and the reader it names, stay until it is read
    /// again. Frames that cannot be read stay so. Every frame read from now on names this
    /// reader (`textReader`).
    func prepareText(for provenance: String) throws {
        let current = try database.query("SELECT value FROM property WHERE name = 'textProvenance'") { $0.text(0) }.first
        guard current != provenance else { return }
        try change {
            // A frame whose reading did not finish waits already.
            try database.run("UPDATE frame SET textState = ? WHERE textState = ?", TextState.notRead.rawValue, TextState.read.rawValue)
            try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('textProvenance', ?)", provenance)
            try database.run("INSERT OR IGNORE INTO textReader (provenance) VALUES (?)", provenance)
        }
    }

    /// Pick one sealed chunk and keep the same bounds for the frames taken from it.
    /// In the background, a frame without a stored reading gets its first try and one retry
    /// before rereads. A recent search takes untried frames before retries within its window.
    static func nextTextChunk(since: Date?, skipping skipped: [Int64]) -> (query: String, condition: String, values: [(any SQLiteBindable)?]) {
        let bound = frameBound(since, skipping: skipped)
        // Match frame_awaitingText, including unfinished frames from before tries were counted.
        // Starting with the frames lets the index scan stop at the first sealed chunk.
        let priority = since == nil ? "(frame.readingID IS NULL AND frame.textTries <= 1) DESC, " : ""
        let query = """
            SELECT frame.chunkID, frame.textState, frame.textTries FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID AND chunk.isSealed = 1
            WHERE frame.textState IN (0, 3) \(bound.condition)
            ORDER BY \(priority)frame.textState, frame.textTries, frame.id DESC LIMIT 1
            """
        return (query, bound.condition, bound.values)
    }

    /// Decode frames in the same state with the same attempt count together, in file order.
    func framesAwaitingText(limit: Int, since: Date? = nil, skipping skipped: [Int64] = []) throws -> [FrameAwaitingText] {
        let next = Self.nextTextChunk(since: since, skipping: skipped)
        return try database.query(
            """
            WITH newest AS (\(next.query))
            SELECT \(Self.frameColumns), window.value FROM frame \(Self.frameJoins)
            WHERE frame.chunkID = (SELECT chunkID FROM newest) AND frame.textState = (SELECT textState FROM newest)
                AND frame.textTries = (SELECT textTries FROM newest) \(next.condition)
            ORDER BY frame.chunkIndex LIMIT ?
            """,
            next.values + next.values + [limit as (any SQLiteBindable)?]
        ) { row in
            let window = row.isNull(Self.frameColumnCount) ? nil
                : try? JSONDecoder().decode(WindowValue.self, from: Data(row.text(Self.frameColumnCount).utf8))
            return FrameAwaitingText(frame: Self.frameReference(row), windowFrame: window?.bounds)
        }
    }

    /// Samples from another display can arrive late. Check the capture time both when
    /// choosing a movie and when choosing frames within it. Skip failures only for this run.
    private static func frameBound(_ since: Date?, skipping skipped: [Int64] = []) -> (condition: String, values: [(any SQLiteBindable)?]) {
        var condition = ""
        var values: [(any SQLiteBindable)?] = []
        if let since {
            condition = "AND frame.date >= ?"
            values.append(since)
        }
        if !skipped.isEmpty {
            condition += " AND frame.id NOT IN (SELECT value FROM json_each(?))"
            values.append(jsonArray(skipped))
        }
        return (condition, values)
    }

    /// How many frames captured since `date` wait for their text to be read, and how many
    /// for their pictures to be found, the frames of chunks not sealed yet among them.
    func framesAwaiting(since date: Date) throws -> (text: Int, pictures: Int) {
        try database.query(
            """
            SELECT COUNT(*) FILTER (WHERE textState IN (0, 3)), COUNT(*) FILTER (WHERE pictureState = 0)
            FROM frame WHERE date >= ?
            """,
            [date]
        ) { (Int($0.integer(0)), Int($0.integer(1))) }.first ?? (0, 0)
    }

    /// How many frames need no more reading for text (read, or unreadable), out of how many there are.
    func textProgress() throws -> (read: Int, total: Int) {
        // What waits in a movie that cannot be read is not read in this run.
        try database.query(
            """
            SELECT (SELECT COUNT(*) FROM frame WHERE textState NOT IN (0, 3)), (SELECT COUNT(*) FROM frame)
                - (SELECT COUNT(*) FROM frame WHERE chunkID IN (SELECT value FROM json_each(?)) AND textState IN (0, 3))
            """,
            [chunksSetAside]
        ) {
            (Int($0.integer(0)), Int($0.integer(1)))
        }.first ?? (0, 0)
    }

    /// How many complete sounds there are, and how many of them were transcribed or found
    /// to hold nothing that could be.
    func speechProgress() throws -> (read: Int, total: Int) {
        try database.query(
            "SELECT (SELECT COUNT(*) FROM sound WHERE track != 'played' AND endDate IS NOT NULL AND textState != 0), (SELECT COUNT(*) FROM sound WHERE track != 'played' AND endDate IS NOT NULL)"
        ) { (Int($0.integer(0)), Int($0.integer(1))) }.first ?? (0, 0)
    }

    // MARK: Markers

    /// Adds a marker at a moment. A marker belongs to its time; what it shows is the frame found there.
    func addMarker(at date: Date) throws {
        try change {
            recordingChanged(from: date)
            try database.run("INSERT OR IGNORE INTO marker (date) VALUES (?)", date)
        }
    }

    /// Deletes the marker at exactly `date`, the marker's own time, which is what it is known by.
    func deleteMarker(at date: Date) throws {
        try change {
            recordingChanged(from: date)
            try database.run("DELETE FROM marker WHERE date = ?", date)
        }
    }

    /// What a toggle of a marker did, with the time of the marker added or deleted.
    enum MarkerChange: Hashable {
        case added(Date)
        case deleted(Date)
    }

    /// Deletes the one marker within `range` nearest to `date`, or adds one at `date` when
    /// the range holds none. Reading and writing are one change, so what it did follows from
    /// what the library holds after every toggle asked for before it.
    func toggleMarker(at date: Date, within range: ClosedRange<Date>) throws -> MarkerChange {
        try change {
            recordingChanged(from: min(date, range.lowerBound))
            let held = try database.query(
                "SELECT date FROM marker WHERE date >= ? AND date <= ?", [range.lowerBound, range.upperBound]
            ) { $0.date(0) }
            if let nearest = held.min(by: { abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date)) }) {
                try database.run("DELETE FROM marker WHERE date = ?", nearest)
                return .deleted(nearest)
            }
            try database.run("INSERT OR IGNORE INTO marker (date) VALUES (?)", date)
            return .added(date)
        }
    }

    /// The times of the markers within a range, in order.
    func markerDates(from start: Date, to end: Date) throws -> [Date] {
        try database.query("SELECT date FROM marker WHERE date >= ? AND date <= ? ORDER BY date", [start, end]) { $0.date(0) }
    }

    // MARK: Reading

    /// Reads several things in one visit, between two changes of the library.
    func read<Answer: Sendable>(_ body: @Sendable (isolated Library) throws -> Answer) rethrows -> Answer { try body(self) }

    /// How many columns `frameColumns` has. Columns a query adds come after them.
    private static let frameColumnCount: Int32 = 10
    private static let frameColumns = """
        frame.id, frame.date, chunk.relativePath, frame.chunkIndex,
        COALESCE(json_extract(window.value, '$.bundleID'), ''), json_extract(window.value, '$.applicationName'),
        json_extract(window.value, '$.title'), json_extract(window.value, '$.url'), chunk.scale,
        chunk.displayID
        """
    /// The display that was active at a moment: the one holding the window that was in
    /// front then, or last before then. `NULL` when no window is on record up to then.
    private static func activeDisplay(at date: String) -> String {
        """
        (SELECT json_extract(value, '$.displayID') FROM span
         WHERE \(isFrontWindow) AND startDate <= \(date)
         ORDER BY startDate DESC, id DESC LIMIT 1)
        """
    }
    /// The moment `date`, in SQL, from which to look back for a picture. For an agent it is
    /// before the stretch of hidden pictures around it, which are then not read one by one.
    private static func lookingBack(from date: String) -> String { hiddenApps == nil ? date : "beforeHiddenPictures(\(date))" }
    private static func lookingAhead(from date: String) -> String { hiddenApps == nil ? date : "afterHiddenPictures(\(date))" }
    private static let isFrontWindow = "kind = 'window' AND json_extract(value, '$.isFront')"

    /// A moment that search found: the frame that shows it and the date it stands for.
    private typealias Candidate = (frame: FrameReference, date: Date)

    /// Restrict the candidates before choosing the last match. A newer frame
    /// still being written must not hide an earlier one that can be shown.
    private static let viewableFrames = "frame AS shown JOIN chunk AS movie ON movie.id = shown.chunkID AND movie.isSealed"

    private static let frameJoins = """
        JOIN chunk ON chunk.id = frame.chunkID AND chunk.isSealed = 1
        LEFT JOIN span AS window ON window.id = frame.windowSpanID
        """

    private static func frameReference(_ row: SQLiteRow) -> FrameReference {
        FrameReference(
            id: row.integer(0), date: row.date(1), chunkRelativePath: row.text(2), chunkIndex: Int(row.integer(3)),
            bundleID: row.text(4), appName: ApplicationAppearance.displayName(row.optionalText(5)) ?? row.text(4), windowTitle: row.optionalText(6), url: row.optionalText(7),
            scale: row.isNull(8) ? nil : row.double(8), displayID: UInt32(row.integer(9))
        )
    }

    /// Whether the same front windows and pauses continued without interruption.
    /// Read only the spans that touch the new part of the timeline.
    func timelineContinues(from start: Date, to end: Date, with ids: Set<Int64>) throws -> Bool {
        let spans = try spans(from: start, to: end, kinds: ActivityController.unrecordedKinds, includingFrontWindows: true)
            .filter { $0.kind == SpanRecord.windowKind || ActivityController.isUnrecorded($0) }
        return spans.count == ids.count && spans.allSatisfy { $0.endDate == nil && ids.contains($0.id) }
    }

    /// An ongoing observation counts throughout its span. A change of a standing
    /// setting counts once. Leaving a Focus on overnight cannot fill the night.
    /// Windows, including those behind another app, can be recorded without a picture.
    private static let recordedActivity = sqlList([
        SpanRecord.windowKind, WindowContentSource.kind, SelectionStateSource.kind, AudioStateSource.inputUseKind, AudioStateSource.outputUseKind,
        CameraStateSource.kind, SpanRecord.speechKind, SpanRecord.interactionKind, SpanRecord.appFocusKind, SpanRecord.nowPlayingKind,
    ])
    private static let recordedChanges = sqlList([
        SpanRecord.focusKind, AudioStateSource.deviceKind, SoundStateSource.recordedMicrophoneKind,
        SystemStateSource.inputSourceKind, SystemStateSource.systemKind, SystemStateSource.powerKind, SystemStateSource.displayKind,
        SessionStateSource.screenLockedKind,
    ])

    /// Each layout keeps its own revision. Remember only recent writes. A
    /// reader older than this list must refresh its entire range.
    private(set) var timelineRevision = 0
    /// The revision at which movies became readable or were removed. A
    /// change of marker, sound or app does not move a neighboring picture.
    private(set) var pictureRevision = 0
    private static let changeLimit = 256
    private var recordingChanges: [Date] = []

    private func recordingChanged(from date: Date = .distantPast, pictures: Bool = false) {
        if recordingChanges.count < Self.changeLimit {
            recordingChanges.append(date)
        } else {
            recordingChanges[timelineRevision % Self.changeLimit] = date
        }
        timelineRevision += 1
        if pictures || date == .distantPast { pictureRevision = timelineRevision }
    }

    func earliestRecordingChange(since revision: Int) -> Date? {
        guard revision < timelineRevision else { return nil }
        guard revision >= timelineRevision - recordingChanges.count else { return .distantPast }
        return (revision..<timelineRevision).reduce(Date.distantFuture) {
            min($0, recordingChanges[$1 % Self.changeLimit])
        }
    }

    /// Sounds have an index of starts. Measure the longest file once to bound
    /// searches for completed recordings. All open recordings together cover
    /// one stretch, from the earliest start, however old that file is.
    private var soundReach: (length: TimeInterval, open: [Int64: Date])?

    private func soundBounds(at date: Date) throws -> (from: Date, open: Date?) {
        if soundReach == nil {
            assert(Self.hiddenApps == nil, "An agent's reading would bound the user's")
            let bounds = try database.query(
                """
                SELECT MAX(endDate - startDate), MIN(startDate) FILTER (WHERE endDate IS NULL)
                FROM sound WHERE track != 'played'
                """
            ) { (length: $0.double(0), first: $0.isNull(1) ? nil : $0.date(1)) }.first
            var open: [Int64: Date] = [:]
            if let first = bounds?.first {
                open = Dictionary(uniqueKeysWithValues: try database.query(
                    "SELECT id, startDate FROM sound WHERE startDate >= ? AND endDate IS NULL AND track != 'played'", [first]
                ) { ($0.integer(0), $0.date(1)) })
            }
            soundReach = (bounds?.length ?? 0, open)
        }
        let from = Self.lastMoment(before: date - (soundReach?.length ?? 0))
        return (from, soundReach?.open.values.min())
    }

    struct TimelineFrame: Sendable, Equatable {
        let id: Int64
        let date: Date
        let displayID: UInt32
    }

    /// All the recordings in the given stretches without a picture, in time
    /// order. Both bounds of each query are included. A result holds up to its
    /// end, exclusive, or names one exact instant when its bounds are equal.
    /// Frames are also returned separately so even a lone picture can be shown.
    func recordedMoments(
        in gaps: [ClosedRange<Date>], includeActivity: Bool = true
    ) throws -> (recorded: [ClosedRange<Date>], frames: [TimelineFrame]) {
        var recorded: [ClosedRange<Date>] = []
        var frames: [TimelineFrame] = []
        for gap in gaps {
            let lower = gap.lowerBound, upper = gap.upperBound
            let pictures = try database.query(
                """
                SELECT frame.id, frame.date, chunk.displayID FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID
                WHERE frame.date BETWEEN ? AND ? AND chunk.isSealed = 1 ORDER BY frame.date, frame.id
                """, [lower, upper]
            ) { TimelineFrame(id: $0.integer(0), date: $0.date(1), displayID: UInt32($0.integer(2))) }
            frames.append(contentsOf: pictures)
            guard includeActivity else {
                for picture in pictures where recorded.last?.lowerBound != picture.date {
                    recorded.append(picture.date...picture.date)
                }
                continue
            }

            let sound = try soundBounds(at: lower)
            // The time tree rounds outwards. Always check the stored times again.
            // For a state change only the start counts, even if it remains open.
            let ranges = try database.query(
                """
                SELECT span.startDate, CASE WHEN span.kind IN \(Self.recordedChanges) THEN span.startDate ELSE span.endDate END
                FROM spanTime CROSS JOIN span ON span.id = spanTime.id
                WHERE spanTime.startDate <= ?2 AND spanTime.endDate >= ?1 AND span.startDate <= ?2
                    AND ((span.kind IN \(Self.recordedActivity)
                            AND (span.endDate IS NULL OR span.endDate > ?1 OR (span.startDate = ?1 AND span.endDate = ?1)))
                        OR (span.kind IN \(Self.recordedChanges) AND span.startDate >= ?1))
                UNION ALL
                SELECT startDate, endDate FROM sound
                WHERE startDate BETWEEN ?3 AND ?2 AND track != 'played' AND endDate > ?1
                UNION ALL SELECT ?4, NULL WHERE ?4 <= ?2
                ORDER BY 1, 2 DESC
                """, [lower, upper, sound.from, sound.open]
            ) { row in (start: row.date(0), end: row.isNull(1) ? nil : row.date(1)) }

            // Sweep spans in order. Inside a recording an event cannot add
            // another stop. Seek between recordings instead of reading every key.
            var cursor = lower
            var frame = pictures.startIndex
            func addPoints(through limit: Date) throws {
                guard cursor <= limit else { return }
                var points = try database.query(
                    """
                    SELECT date FROM event WHERE date BETWEEN ?1 AND ?2
                    UNION ALL SELECT date FROM marker WHERE date BETWEEN ?1 AND ?2
                    ORDER BY 1
                    """, [cursor, limit]
                ) { $0.date(0) }
                while frame < pictures.endIndex, pictures[frame].date <= limit {
                    if pictures[frame].date >= cursor { points.append(pictures[frame].date) }
                    frame += 1
                }
                for date in points.sorted() where recorded.last?.lowerBound != date {
                    recorded.append(date...date)
                }
            }
            var throughEnd = false
            for range in ranges {
                let start = max(range.start, lower)
                let end = min(range.end ?? upper, upper)
                guard end >= start else { continue }
                if cursor < start { try addPoints(through: Self.lastMoment(before: start)) }
                if let previous = recorded.last, previous.upperBound >= start, previous.lowerBound >= lower {
                    if end > previous.upperBound {
                        recorded[recorded.count - 1] = previous.lowerBound...end
                    } else if start == end, start == previous.upperBound, previous.lowerBound < start {
                        recorded.append(start...start)
                    }
                } else {
                    recorded.append(start...end)
                }
                cursor = max(cursor, end)
                if (range.end ?? .distantFuture) > upper {
                    throughEnd = true
                    break
                }
            }
            if throughEnd {
                if recorded.last?.lowerBound != upper { recorded.append(upper...upper) }
            } else {
                try addPoints(through: upper)
            }
        }
        return (recorded, frames)
    }

    /// Seek to the nearest point or beginning of a recording on each source.
    /// Every branch takes one end of its date index. Sound used only to cancel
    /// an echo is never itself a recording for playback.
    private func recordingBoundary(at date: Date, before: Bool) throws -> Date? {
        let aggregate = before ? "MAX" : "MIN"
        let comparison = before ? "<" : ">="
        let candidate = try database.query(
            """
            SELECT \(aggregate)(moment) FROM (
                SELECT \(aggregate)(frame.date) AS moment FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID
                    WHERE frame.date \(comparison) ?1 AND chunk.isSealed = 1
                UNION ALL SELECT \(aggregate)(date) FROM marker WHERE date \(comparison) ?1
                UNION ALL SELECT \(aggregate)(date) FROM event WHERE date \(comparison) ?1
                UNION ALL SELECT \(aggregate)(startDate) FROM sound WHERE startDate \(comparison) ?1 AND track != 'played'
                UNION ALL SELECT \(aggregate)(startDate) FROM span WHERE startDate \(comparison) ?1
                    AND \(Self.isFrontWindow)
            )
            """, [date]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
        // Bound this last seek by the other sources. A library with only
        // windows need not walk them all looking for a different kind of span.
        let limit = candidate ?? (before ? Date.distantPast : Date.distantFuture)
        let observation = try database.query(
            """
            SELECT \(aggregate)(startDate) FROM span
            WHERE startDate \(comparison) ?1 AND startDate \(before ? ">" : "<") ?2
                AND (kind IN \(Self.recordedActivity) OR kind IN \(Self.recordedChanges))
            """, [date, limit]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
        return observation ?? candidate
    }

    /// How far a recording that started before the boundary reached. The
    /// nearest start bounds the search even when several devices overlap.
    private func recordingEnd(after start: Date, before date: Date) throws -> Date? {
        let sound = try soundBounds(at: start)
        if let open = sound.open, open < date { return date }
        return try database.query(
            """
            SELECT MAX(finish) FROM (
                SELECT MAX(COALESCE(span.endDate, ?2)) AS finish FROM spanTime CROSS JOIN span ON span.id = spanTime.id
                WHERE spanTime.startDate <= ?2 AND spanTime.endDate >= ?1
                    AND span.startDate < ?2 AND (span.endDate IS NULL OR span.endDate > ?1)
                    AND span.kind IN \(Self.recordedActivity)
                UNION ALL
                SELECT MAX(endDate) FROM sound
                WHERE startDate >= ?3 AND startDate < ?2 AND track != 'played' AND endDate > ?1
            )
            """, [start, date, sound.from]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
    }

    /// An earlier page starts at the last recording before the page already loaded.
    func lastRecordedDate(before date: Date) throws -> Date? {
        guard let latest = try recordingBoundary(at: date, before: true) else { return nil }
        guard let end = try recordingEnd(after: latest, before: date) else { return latest }
        return max(latest, Self.lastMoment(before: min(date, end)))
    }

    /// A chosen time may itself lie in a recording that began earlier.
    func firstRecordedDate(onOrAfter date: Date) throws -> Date? {
        if try recordingEnd(after: date, before: date) != nil { return date }
        return try recordingBoundary(at: date, before: false)
    }

    /// The stretches during which a window was in front, within a range, in order.
    func frontWindows(from start: Date, to end: Date) throws -> [FrontWindowRecord] {
        // For a point on the timeline, seek straight to the windows around
        // the point. For a whole timeline, walk the ordered window index.
        let near = end.timeIntervalSince(start) <= 2 * TimelineLayout.gapThreshold
        return try database.query(
            """
            SELECT span.id, json_extract(value, '$.bundleID'), json_extract(value, '$.applicationName'),
                json_extract(value, '$.title'), json_extract(value, '$.url'), json_extract(value, '$.displayID'),
                span.startDate, span.endDate, source
            FROM \(near ? "spanTime CROSS JOIN span ON span.id = spanTime.id" : "span")
            WHERE \(Self.isFrontWindow) AND span.startDate <= ?1
                AND (span.endDate IS NULL OR span.endDate > ?2 OR (span.startDate = ?2 AND span.endDate = ?2))
                \(near ? "AND spanTime.startDate <= ?1 AND spanTime.endDate >= ?2" : "")
            ORDER BY span.startDate, span.id
            """,
            [end, start]
        ) { row in
            FrontWindowRecord(
                id: row.integer(0), bundleID: row.text(1), appName: ApplicationAppearance.displayName(row.optionalText(2)) ?? row.text(1), windowTitle: row.optionalText(3),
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
    func frame(at date: Date, within recording: ClosedRange<Date>? = nil) throws -> FrameReference? {
        func frame(_ comparison: String, order: String, onActiveDisplay: Bool) throws -> FrameReference? {
            // Seek from the playhead, not the far end of the recording. A
            // second bound in the same direction can make SQLite walk the
            // entire run. Keep the frame index ahead of the movie lookup.
            let joins = recording == nil ? Self.frameJoins : "CROSS \(Self.frameJoins)"
            let before = comparison == "<="
            let boundary = before ? "AND frame.date >= ?2" : "AND frame.date <= ?2"
            return try database.query(
                """
                SELECT \(Self.frameColumns) FROM frame \(joins)
                WHERE frame.date \(comparison) \(before ? Self.lookingBack(from: "?1") : Self.lookingAhead(from: "?1")) \(recording == nil ? "" : boundary)
                \(onActiveDisplay ? "AND chunk.displayID = \(Self.activeDisplay(at: "?1"))" : "")
                ORDER BY frame.date \(order), frame.id \(order) LIMIT 1
                """,
                recording.map { [date, before ? $0.lowerBound : $0.upperBound] } ?? [date], map: Self.frameReference
            ).first
        }
        // At a restart prefer an actual picture of the new run on another
        // display to one that has not been taken yet on the active display.
        if let recording, recording.lowerBound != .distantPast {
            return try frame("<=", order: "DESC", onActiveDisplay: true) ?? frame("<=", order: "DESC", onActiveDisplay: false)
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

    func frame(id: Int64, on deviceID: Int64? = nil) throws -> FrameReference? {
        try database.query(
            """
            SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
            WHERE frame.id = ?1 AND (?2 IS NULL OR window.deviceID IS NULL OR window.deviceID = ?2)
            """, [id, deviceID], map: Self.frameReference
        ).first
    }

    /// The local hours with at least one recording. Probe the range indexes
    /// once per hour instead of grouping every frame and input event in a month.
    func activeHours(from start: Date, to end: Date, timeZone: TimeZone = .current) throws -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard start < end else { return [] }
        var hour = calendar.startOfDay(for: start)
        var hours: [Date] = []
        var midnight = hour
        while hour < end {
            // The date picker starts its hours afresh at each local midnight.
            if hour == midnight {
                guard let day = calendar.dateInterval(of: .day, for: hour), day.end > hour else { break }
                midnight = day.end
            }
            let next = min(hour + 3600, midnight)
            let lower = max(start, hour), upper = min(end, next)
            defer { hour = next }
            guard lower < upper else { continue }
            let sound = try soundBounds(at: lower)
            if let open = sound.open, open < upper {
                hours.append(hour)
                continue
            }
            if try database.query(
                """
                SELECT 1 WHERE EXISTS(SELECT 1 FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID
                    WHERE frame.date >= ?1 AND frame.date < ?2 AND chunk.isSealed = 1)
                    OR EXISTS(SELECT 1 FROM event WHERE date >= ?1 AND date < ?2)
                    OR EXISTS(SELECT 1 FROM marker WHERE date >= ?1 AND date < ?2)
                    OR EXISTS(SELECT 1 FROM span WHERE startDate >= ?1 AND startDate < ?2
                        AND (kind IN \(Self.recordedChanges) OR kind IN \(Self.recordedActivity)
                            OR (\(Self.isFrontWindow))))
                    OR EXISTS(SELECT 1 FROM spanTime CROSS JOIN span ON span.id = spanTime.id
                        WHERE spanTime.startDate <= ?1 AND spanTime.endDate >= ?1
                            AND span.startDate < ?1 AND (span.endDate IS NULL OR span.endDate > ?1)
                            AND span.kind IN \(Self.recordedActivity))
                    OR EXISTS(SELECT 1 FROM sound WHERE startDate >= ?3 AND startDate < ?2
                        AND track != 'played' AND endDate > ?1)
                """, [lower, upper, sound.from], map: { _ in true }
            ).first == true { hours.append(hour) }
        }
        return hours
    }

    /// The pictures immediately around a moment on any display. The same
    /// neighbors hold throughout the open interval between the two dates.
    nonisolated struct ScreenRecordings {
        let previous: Date?
        let next: Date?

        func surround(_ date: Date) -> Bool {
            (previous ?? .distantPast) < date && date < (next ?? .distantFuture)
        }
    }

    /// Seek in the frame index in each direction. Only sealed movies are
    /// readable. A marker, a sound or a change of window has no bearing here.
    func screenRecordings(around date: Date) throws -> ScreenRecordings {
        try database.query(
            """
            SELECT (SELECT frame.date FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID
                    WHERE frame.date < ?1 AND chunk.isSealed = 1 ORDER BY frame.date DESC LIMIT 1),
                   (SELECT frame.date FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID
                    WHERE frame.date > ?1 AND chunk.isSealed = 1 ORDER BY frame.date LIMIT 1)
            """, [date]
        ) { row in
            ScreenRecordings(previous: row.isNull(0) ? nil : row.date(0), next: row.isNull(1) ? nil : row.date(1))
        }[0]
    }

    /// Recheck both the choice and the movie after a jump loads older history.
    /// A new picture may have appeared in between or the old one been removed.
    func screenRecording(at target: Date, adjacentTo date: Date, selected: Int64? = nil) throws -> FrameReference? {
        let recordings = try screenRecordings(around: date)
        guard recordings.previous == target || recordings.next == target else { return nil }
        if let selected {
            guard let picture = try frame(id: selected), picture.date == target else { return nil }
            return picture
        }
        return try frame(exactlyAt: target)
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
    func applications() throws -> [(bundleID: String, name: String?)] {
        // A window is hidden by its own app alone, so an agent's list is the user's without
        // the excluded apps. Read over the permitted rows, the list would read every window
        // of each excluded app in one statement.
        if let hidden = Self.hiddenApps {
            return try Self.$hiddenApps.withValue(nil) { try applications() }.filter { !hidden.isExcluded($0.bundleID) }
        }
        return try database.query(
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
        ) { ($0.text(0), ApplicationAppearance.displayName($0.optionalText(1))) }
    }

    /// The sites, by host, whose pages a window in front showed, the site most recently in
    /// front first (the order `applications()` gives apps), each with its icon when the
    /// library holds one.
    func sites() throws -> [(host: String, icon: Data?)] {
        try database.query(
            """
            SELECT seen.host, site.icon FROM (
                SELECT \(WindowCondition.hostFunction)(json_extract(value, '$.url')) AS host, MAX(startDate) AS lastDate FROM span
                WHERE kind = 'window' AND json_extract(value, '$.isFront') AND json_extract(value, '$.url') IS NOT NULL
                GROUP BY host HAVING host IS NOT NULL
            ) AS seen LEFT JOIN site ON site.host = seen.host
            ORDER BY seen.lastDate DESC
            """
        ) { ($0.text(0), $0.isNull(1) ? nil : $0.data(1)) }
    }

    // MARK: People

    /// The user's own handles, as the records say them: the recipients of a message received
    /// in a conversation that the system gave and does not call a group. Such a conversation
    /// has two sides, and the other one sent the message. Nothing else marks them, so they
    /// are worked out here, each time, and not stored.
    func ownHandles() throws -> Set<PersonHandle> {
        // Each handle that received anything, once, by the index of those rows; it is the
        // user's when one of the messages it received is of such a conversation. A message
        // is looked up as an event and as a span apart, so that each uses its index.
        let received = { (row: String) in
            """
            EXISTS (
                SELECT 1 FROM interactionParticipant AS received
                JOIN interaction AS message ON message.\(row) = received.\(row)
                JOIN conversation ON conversation.id = message.conversationID
                WHERE received.handle = receiving.handle AND received.app IS receiving.app
                    AND received.role = 'recipient' AND received.direction = 'received' AND conversation.isGroup = 0
            )
            """
        }
        return Set(try database.query(
            """
            SELECT receiving.handle, receiving.app FROM (
                SELECT handle, app FROM interactionParticipant WHERE role = 'recipient' AND direction = 'received' GROUP BY handle, app
            ) AS receiving
            WHERE \(received("eventID")) OR \(received("spanID"))
            """
        ) { PersonHandle(identifier: $0.text(0), app: $0.optionalText(1)) })
    }

    /// The handles of the people the user had interactions with, the most recently used
    /// first, one record each, the user's own left out (`ownHandles()`). The library joins
    /// none of them: which handles are one person's is for the user's contacts to say
    /// (`PeopleDirectory`), read when people are shown, and never a name, which two people
    /// can share.
    func personHandles() throws -> [PersonHandleRecord] {
        // One row for each name and contact a handle was given with, at its latest use; the
        // app is read only from the value of the handle's latest interaction.
        let uses = try database.query(
            """
            WITH uses AS (
                SELECT used.handle, used.app, used.contact, used.name, MAX(COALESCE(span.startDate, event.date)) AS date,
                    used.spanID, used.eventID
                FROM interactionParticipant AS used LEFT JOIN span ON span.id = used.spanID LEFT JOIN event ON event.id = used.eventID
                GROUP BY used.handle, used.app, used.contact, used.name
            )
            SELECT handle, app, contact, name, date,
                CASE WHEN date = MAX(date) OVER (PARTITION BY handle, app) THEN json_extract(COALESCE(
                    (SELECT value FROM span WHERE id = uses.spanID), (SELECT value FROM event WHERE id = uses.eventID)
                ), '$.bundleID') END
            FROM uses ORDER BY date DESC, handle, app
            """
        ) { row in
            (handle: PersonHandle(identifier: row.text(0), app: row.optionalText(1)), contact: row.optionalText(2),
             name: row.optionalText(3), date: row.date(4), bundleID: row.optionalText(5))
        }
        let own = try ownHandles()
        var records: [PersonHandle: (name: String?, last: Date, bundleID: String?, contacts: [String])] = [:]
        var order: [PersonHandle] = []
        // The uses come newest first, so the first of a handle is its latest.
        for use in uses where !own.contains(use.handle) {
            var record = records[use.handle] ?? {
                order.append(use.handle)
                return (nil, use.date, nil, [])
            }()
            if record.name == nil { record.name = use.name }
            if record.bundleID == nil { record.bundleID = use.bundleID }
            if let contact = use.contact, !record.contacts.contains(contact) { record.contacts.append(contact) }
            records[use.handle] = record
        }
        return order.compactMap { handle in
            records[handle].map { PersonHandleRecord(handle: handle, name: $0.name, lastDate: $0.last, bundleID: $0.bundleID, contacts: $0.contacts) }
        }
    }

    /// Whether the library holds anyone the user had interactions with.
    func hasPersonHandles() throws -> Bool {
        try database.query("SELECT EXISTS (SELECT 1 FROM interactionParticipant WHERE role != 'recipient' OR direction IS NOT 'received')") { $0.bool(0) }.first ?? false
    }

    /// The interactions that list any of the handles, as the sender, a recipient or the other
    /// side of a call, the newest first: those in the period when one is given, of the apps
    /// when some are given, by bundle identifier in any case. A message to a group that a
    /// person received beside the user is among theirs.
    /// An interaction is of no site, so none is found when sites are asked for.
    /// - Parameter limit: How many are given, the newest; `nil` for all. Only those are read whole.
    func interactions(
        with handles: Set<PersonHandle>, windows: WindowCondition = WindowCondition(), period: DateInterval? = nil, limit: Int? = nil
    ) throws -> [InteractionRecord] {
        guard !handles.isEmpty, windows.hosts.isEmpty else { return [] }
        // The rows are chosen by their dates alone, and the values read of those chosen.
        let chosen = try database.query(
            """
            SELECT 0, span.id, span.startDate FROM span WHERE \(Self.lists("span"))
            UNION ALL
            SELECT 1, event.id, event.date FROM event WHERE \(Self.lists("event"))
            ORDER BY \(Self.listedOrder) LIMIT ?5
            """,
            try Self.listBindings(handles: handles, windows: windows, period: period) + [limit ?? -1]
        ) { Self.interactionRow(isEvent: $0.integer(0) == 1, id: $0.integer(1)) }
        return try interactions(chosen)
    }

    /// The interactions that list any of the handles and whose words hold every word of the
    /// query, latest first: the words of what the interaction is (`InteractionValue.title`:
    /// the kind and the people) and the name of its group, each word of the query begun as a
    /// search begins it. The words are looked for in the labels of the interactions, each
    /// once, and only the values of the interactions chosen are read.
    func interactions(
        with handles: Set<PersonHandle>, windows: WindowCondition = WindowCondition(), period: DateInterval? = nil, naming terms: [String], limit: Int
    ) throws -> [InteractionRecord] {
        guard !handles.isEmpty, windows.hosts.isEmpty else { return [] }
        // Every interaction of the people, latest first, with its label: identifiers alone.
        let listed = try database.query(
            """
            SELECT 0, span.id, span.startDate, interaction.labelID FROM span JOIN interaction ON interaction.spanID = span.id WHERE \(Self.lists("span"))
            UNION ALL
            SELECT 1, event.id, event.date, interaction.labelID FROM event JOIN interaction ON interaction.eventID = event.id WHERE \(Self.lists("event"))
            ORDER BY \(Self.listedOrder)
            """,
            try Self.listBindings(handles: handles, windows: windows, period: period)
        ) { (row: Self.interactionRow(isEvent: $0.integer(0) == 1, id: $0.integer(1)), label: $0.integer(3)) }
        let labels = try database.query(
            "SELECT label.id, label.value FROM json_each(?) AS asked JOIN interactionLabel AS label ON label.id = asked.value",
            [Self.jsonArray(Array(Set(listed.map(\.label))))]
        ) { row in (try? JSONDecoder().decode(InteractionValue.self, from: Data(row.text(1).utf8))).map { (id: row.integer(0), value: $0) } }
            .compactMap(\.self)
        let named = Set(Self.values(labels.map(\.value), naming: terms).map { labels[$0].id })
        return try interactions(listed.filter { named.contains($0.label) }.prefix(limit).map(\.row))
    }

    /// The order of interactions listed as `isEvent`, `id` and date: the latest first.
    private static let listedOrder = "3 DESC, 1, 2 DESC"

    private static func interactionRow(isEvent: Bool, id: Int64) -> InteractionRecord.Row {
        isEvent ? .event(id) : .span(id)
    }

    /// The interactions of the rows, in their order.
    private func interactions(_ rows: [InteractionRecord.Row]) throws -> [InteractionRecord] {
        guard !rows.isEmpty else { return [] }
        let asked = rows.map { row in
            switch row {
            case .span(let id): "[0,\(id)]"
            case .event(let id): "[1,\(id)]"
            }
        }
        return try database.query(
            """
            SELECT json_extract(asked.value, '$[0]'), json_extract(asked.value, '$[1]'), COALESCE(span.deviceID, event.deviceID),
                COALESCE(span.startDate, event.date), span.endDate, COALESCE(span.value, event.value)
            FROM json_each(?1) AS asked
            LEFT JOIN span ON json_extract(asked.value, '$[0]') = 0 AND span.id = json_extract(asked.value, '$[1]')
            LEFT JOIN event ON json_extract(asked.value, '$[0]') = 1 AND event.id = json_extract(asked.value, '$[1]')
            ORDER BY asked.key
            """,
            ["[" + asked.joined(separator: ",") + "]"]
        ) { row -> InteractionRecord? in
            guard !row.isNull(5), let value = try? JSONDecoder().decode(InteractionValue.self, from: Data(row.text(5).utf8)) else { return nil }
            return InteractionRecord(
                row: Self.interactionRow(isEvent: row.integer(0) == 1, id: row.integer(1)), deviceID: row.integer(2),
                date: row.date(3), endDate: row.isNull(4) ? nil : row.date(4), value: value
            )
        }.compactMap(\.self)
    }

    /// The SQL that holds for a row of `table`, `span` or `event`, that is an interaction
    /// which lists one of the handles bound at `?1`, begins within `?2` to `?3` and is of
    /// one of the apps bound at `?4` when some are (`listBindings(handles:windows:period:)`).
    /// For the contents of calls, any overlap counts. The call itself is listed by its start.
    private static func lists(_ table: String, duringCall: Bool = false) -> String {
        let time = table == "span" && duringCall ? "span.startDate < ?3 AND span.endDate > ?2" : "\(table).\(table == "span" ? "startDate" : "date") BETWEEN ?2 AND ?3"
        return """
        \(table).id IN (
            SELECT used.\(table)ID FROM json_each(?1) AS asked
            JOIN interactionParticipant AS used ON used.handle = json_extract(asked.value, '$[0]') AND used.app IS json_extract(asked.value, '$[1]')
            WHERE used.\(table)ID IS NOT NULL
        ) AND \(time)
            AND (?4 IS NULL OR lower(json_extract(\(table).value, '$.bundleID')) IN (SELECT value FROM json_each(?4)))
        """
    }

    private static func listBindings(handles: Set<PersonHandle>, windows: WindowCondition, period: DateInterval?) throws -> [(any SQLiteBindable)?] {
        let asked = try JSONSerialization.data(withJSONObject: handles.sorted().map { [$0.identifier, $0.app.map { $0 as Any } ?? NSNull()] })
        let apps = windows.bundleIDs.isEmpty ? nil : String(
            decoding: try JSONSerialization.data(withJSONObject: Set(windows.bundleIDs.map { $0.lowercased() }).sorted()), as: UTF8.self
        )
        return [String(decoding: asked, as: UTF8.self), period?.start ?? .distantPast, period?.end ?? .distantFuture, apps]
    }

    /// The stretches about the interactions that list any of the handles, in order and apart:
    /// what the user saw and heard while they took place. A call whose length the system
    /// gave holds the whole call. A message holds the stretch in which a window of its app
    /// was in front on this Mac at its moment, when the window's title is a name that the
    /// same record gives of a party or of its group
    /// (`InteractionValue.partyNames(apartFrom:)`): the window then shows that conversation,
    /// and not another of the same app. A message at a moment no such window was in front,
    /// such as one on another device, has no stretch. A call can cross into the
    /// period from before it. Only messages with a window of their app in front
    /// are read whole.
    /// - Parameter own: The user's own handles (`ownHandles()`).
    func stretches(
        ofInteractionsWith handles: Set<PersonHandle>, windows: WindowCondition = WindowCondition(), period: DateInterval? = nil, own: Set<PersonHandle>
    ) throws -> [DateInterval] {
        guard !handles.isEmpty, windows.hosts.isEmpty else { return [] }
        let bindings = try Self.listBindings(handles: handles, windows: windows, period: period)
        var stretches = try database.query(
            "SELECT span.startDate, span.endDate FROM span WHERE \(Self.lists("span", duringCall: true))", bindings
        ) { DateInterval(start: $0.date(0), end: max($0.date(1), $0.date(0))) }
        // Windows in front follow one another, so the latest begun at a moment is the one in front then.
        let shown = try database.query(
            """
            SELECT event.value, window.startDate, COALESCE(window.endDate, ?5), json_extract(window.value, '$.title') FROM event
            JOIN span AS window ON window.id = (
                SELECT id FROM span WHERE \(Self.isFrontWindow) AND startDate <= event.date ORDER BY startDate DESC LIMIT 1
            )
            WHERE \(Self.lists("event")) AND (window.endDate IS NULL OR window.endDate > event.date) AND json_extract(window.value, '$.title') IS NOT NULL
                AND lower(json_extract(window.value, '$.bundleID')) = lower(json_extract(event.value, '$.bundleID'))
            """,
            bindings + [Date()]
        ) { (value: $0.text(0), stretch: DateInterval(start: $0.date(1), end: max($0.date(2), $0.date(1))), title: $0.text(3)) }
        stretches += shown.filter { window in
            (try? JSONDecoder().decode(InteractionValue.self, from: Data(window.value.utf8)))?.partyNames(apartFrom: own).contains(window.title) == true
        }.map(\.stretch)
        return Self.merged(stretches)
    }

    /// The names a person goes by: the name of their card of the user's contacts, and each
    /// name the system gave with one of their handles. A name is shared when the system
    /// gave it with a handle that is not theirs, nor the user's own, as well.
    /// - Parameter own: The user's own handles (`ownHandles()`).
    func names(of person: SearchPerson, own: Set<PersonHandle>) throws -> [PersonName] {
        let asked = try JSONSerialization.data(withJSONObject: person.handles.sorted().map { [$0.identifier, $0.app.map { $0 as Any } ?? NSNull()] })
        var names = try database.query(
            """
            SELECT DISTINCT used.name FROM json_each(?1) AS asked
            JOIN interactionParticipant AS used ON used.handle = json_extract(asked.value, '$[0]') AND used.app IS json_extract(asked.value, '$[1]')
            WHERE used.name IS NOT NULL ORDER BY used.name
            """,
            [String(decoding: asked, as: UTF8.self)]
        ) { $0.text(0) }
        if let name = person.name, !names.contains(name) { names.insert(name, at: 0) }
        names = names.filter { name in name.contains { $0.isLetter || $0.isNumber } }
        return try names.map { name in
            let holders = try database.query("SELECT DISTINCT handle, app FROM interactionParticipant WHERE name = ?", [name]) {
                PersonHandle(identifier: $0.text(0), app: $0.optionalText(1))
            }
            return PersonName(name: name, isShared: holders.contains { !person.handles.contains($0) && !own.contains($0) })
        }
    }

    /// The stretches in which a window titled with exactly one of the names was in front, in
    /// an app in which one of the handles has interactions, in order, each with the name and
    /// the window's span: a window that an app names for a conversation carries the name of
    /// the person or the group. This matches a title and a name as text, and says nothing of
    /// who the window showed. Apps are compared by bundle identifier without case.
    func windows(titled names: [String], inApplicationsOf handles: Set<PersonHandle>) throws -> [TitledWindow] {
        guard !names.isEmpty, !handles.isEmpty else { return [] }
        let titled = try database.query(
            """
            SELECT id, startDate, COALESCE(endDate, ?2), json_extract(value, '$.title'), lower(json_extract(value, '$.bundleID')) FROM span
            WHERE \(Self.isFrontWindow) AND json_extract(value, '$.title') IN (SELECT value FROM json_each(?1))
            ORDER BY startDate
            """,
            [String(decoding: try JSONSerialization.data(withJSONObject: names), as: UTF8.self), Date()]
        ) { (window: TitledWindow(spanID: $0.integer(0), stretch: DateInterval(start: $0.date(1), end: max($0.date(2), $0.date(1))), name: $0.text(3)), app: $0.text(4)) }
        // Few windows carry such a title, so the apps are asked about one by one, and only theirs.
        let bindings = try Self.listBindings(handles: handles, windows: WindowCondition(), period: nil)
        var hasInteractions: [String: Bool] = [:]
        for app in Set(titled.map(\.app)) {
            hasInteractions[app] = try database.query(
                """
                SELECT EXISTS (SELECT 1 FROM event WHERE \(Self.lists("event")) AND lower(json_extract(event.value, '$.bundleID')) = ?5)
                    OR EXISTS (SELECT 1 FROM span WHERE \(Self.lists("span")) AND lower(json_extract(span.value, '$.bundleID')) = ?5)
                """,
                bindings + [app]
            ) { $0.bool(0) }.first ?? false
        }
        return titled.filter { hasInteractions[$0.app] == true }.map(\.window)
    }

    /// Stretches in order, those that touch or overlap made one.
    nonisolated static func merged(_ stretches: [DateInterval]) -> [DateInterval] {
        var merged: [DateInterval] = []
        for stretch in stretches.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, stretch.start <= last.end {
                merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, stretch.end))
            } else {
                merged.append(stretch)
            }
        }
        return merged
    }

    /// A moment can have other recordings while it has no picture. Ask the
    /// screen layout alone so that an event cannot bring back an older picture.
    func recordedFrames(at dates: [Date]) throws -> [Date: FrameReference] {
        guard let first = dates.min(), let last = dates.max() else { return [:] }
        let reach = TimelineLayout.gapThreshold
        let now = min(Date(), last.addingTimeInterval(reach))
        let start = first.addingTimeInterval(-reach)
        let layout = try TimelineLayout.load(from: self, since: start, through: now, extending: nil, includeRecordedMoments: false)
        var frames: [Date: FrameReference] = [:]
        for date in Set(dates) where date <= now {
            guard !layout.isEmpty, date >= layout.start else { continue }
            let offset = layout.offset(for: date)
            if let detached = layout.detachedFrame(at: offset) {
                frames[date] = try frame(id: detached.id)
            } else if layout.screenGap(containing: offset) == nil {
                frames[date] = try frame(at: date)
            }
        }
        return frames
    }

    /// Step from one bundle identifier to the next through the index on spans
    /// or events. The work grows with the number of apps. Match case only
    /// after this walk, so the expression still matches the index.
    static func recordedApplications(in table: String) -> String {
        """
        WITH RECURSIVE recorded(bundleID) AS (
            SELECT MIN(json_extract(value, '$.bundleID')) FROM \(table)
            UNION ALL
            SELECT (
                SELECT MIN(json_extract(value, '$.bundleID')) FROM \(table)
                WHERE json_extract(value, '$.bundleID') > recorded.bundleID
            ) FROM recorded WHERE bundleID IS NOT NULL
        )
        SELECT bundleID FROM recorded WHERE bundleID IS NOT NULL
        """
    }

    /// A still can outlive its window. It shows at its own instant only.
    private func frame(exactlyAt date: Date, on deviceID: Int64? = nil) throws -> FrameReference? {
        try database.query(
            """
            SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
            WHERE frame.date = ?1 AND (?2 IS NULL OR window.deviceID IS NULL OR window.deviceID = ?2)
            ORDER BY (chunk.displayID = \(Self.activeDisplay(at: "?1"))) DESC, frame.id DESC LIMIT 1
            """, [date, deviceID], map: Self.frameReference
        ).first
    }

    /// Every app the library has records of, by its bundle identifier as recorded: the
    /// apps of windows on this Mac and of what the system reported of the user's devices.
    func applicationIdentifiers() throws -> [String] {
        var identifiers = Set<String>()
        for table in ["span", "event"] {
            identifiers.formUnion(try database.query(
                "SELECT bundleID FROM (\(Self.recordedApplications(in: table))) WHERE bundleID != ''"
            ) { $0.text(0) })
        }
        return identifiers.sorted()
    }

    /// The saved looks of recorded apps, by bundle identifier.
    func applicationAppearances() throws -> [String: ApplicationAppearance] {
        let rows = try database.query("SELECT bundleID, icon, red, green, blue, name FROM application") {
            ($0.text(0), ApplicationAppearance(
                name: ApplicationAppearance.displayName($0.optionalText(5)), icon: $0.data(1), red: $0.double(2), green: $0.double(3), blue: $0.double(4)
            ))
        }
        return Dictionary(rows) { _, last in last }
    }

    /// Saves how an app looks, replacing what was saved before. Nothing is written when
    /// the app looks as it did, or when the library has no records of it to show it for.
    /// - Parameter bundleID: The app's bundle identifier as its records hold it.
    func save(_ appearance: ApplicationAppearance, forApplication bundleID: String) throws {
        try change {
            try database.run(
                """
                INSERT INTO application (bundleID, icon, red, green, blue, name)
                SELECT ?, ?, ?, ?, ?, ?
                WHERE EXISTS (SELECT 1 FROM span WHERE json_extract(value, '$.bundleID') = ?)
                    OR EXISTS (SELECT 1 FROM event WHERE json_extract(value, '$.bundleID') = ?)
                ON CONFLICT (bundleID) DO UPDATE SET
                    icon = excluded.icon, red = excluded.red, green = excluded.green, blue = excluded.blue, name = excluded.name
                WHERE icon IS NOT excluded.icon OR red IS NOT excluded.red OR green IS NOT excluded.green
                    OR blue IS NOT excluded.blue OR name IS NOT excluded.name
                """,
                bundleID, appearance.icon, appearance.red, appearance.green, appearance.blue, appearance.name, bundleID, bundleID
            )
        }
    }

    /// What Apple's lookup said of apps, by bundle identifier in lower case.
    func storeApplications() throws -> [String: StoreApplicationRecord] {
        let rows = try database.query(
            "SELECT bundleID, storefront, askedDate, expiryDate, storeID, name, seller, artworkURL, artwork FROM storeApplication"
        ) { row in
            StoreApplicationRecord(
                bundleID: row.text(0), storefront: row.text(1), askedDate: row.date(2), expiryDate: row.date(3),
                listing: ApplicationAppearance.displayName(row.optionalText(5)).map { name in
                    StoreApplicationRecord.Listing(
                        storeID: row.optionalInteger(4), name: name, seller: row.optionalText(6),
                        artworkURL: row.optionalText(7).flatMap(URL.init(string:)), artwork: row.isNull(8) ? nil : row.data(8)
                    )
                }
            )
        }
        return Dictionary(rows.map { ($0.bundleID, $0) }) { _, last in last }
    }

    /// Keeps what Apple's lookup said of apps, each in place of what was kept for it before.
    func save(_ records: [StoreApplicationRecord]) throws {
        guard !records.isEmpty else { return }
        try change {
            for record in records {
                try database.run(
                    """
                    INSERT OR REPLACE INTO storeApplication
                        (bundleID, storefront, askedDate, expiryDate, storeID, name, seller, artworkURL, artwork)
                    SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?
                    WHERE EXISTS (SELECT 1 FROM span WHERE lower(json_extract(value, '$.bundleID')) = lower(?1))
                        OR EXISTS (SELECT 1 FROM event WHERE lower(json_extract(value, '$.bundleID')) = lower(?1))
                    """,
                    record.bundleID, record.storefront, record.askedDate, record.expiryDate,
                    record.listing?.storeID, record.listing?.name, record.listing?.seller, record.listing?.artworkURL?.absoluteString,
                    record.listing?.artwork
                )
            }
        }
    }

    /// The site kept for a host; `nil` when it was not asked for its icon yet.
    func site(host: String) throws -> SiteRecord? {
        try database.query("SELECT host, icon, checkedDate FROM site WHERE host = ?", [host]) {
            SiteRecord(host: $0.text(0), icon: $0.isNull(1) ? nil : $0.data(1), checkedDate: $0.date(2))
        }.first
    }

    /// Keeps what a site gave when it was asked for its icon, in place of what was kept before.
    /// - Parameter allowed: Read where the answer is written, after any wait for the library.
    /// - Returns: Whether `allowed` let the answer be kept.
    @discardableResult
    func save(_ site: SiteRecord, if allowed: @Sendable () -> Bool = { true }) throws -> Bool {
        try change {
            guard allowed() else { return false }
            try database.run(
                """
                INSERT INTO site (host, icon, checkedDate)
                SELECT ?, ?, ?
                WHERE EXISTS (SELECT 1 FROM span WHERE kind = '\(SpanRecord.windowKind)'
                    AND \(WindowCondition.hostFunction)(json_extract(value, '$.url')) = ?1)
                ON CONFLICT (host) DO UPDATE SET icon = excluded.icon, checkedDate = excluded.checkedDate
                """,
                site.host, site.icon, site.checkedDate
            )
            return true
        }
    }

    /// Choose the words once, before starting any search or making its vectors.
    /// Filters limit results, but only the agent's exclusions limit the vocabulary.
    func queryForSearch(
        _ query: SearchQuery, spelling: SearchSpelling, asTyped: Bool, withPictures: Bool
    ) async throws -> SearchQuery {
        guard !asTyped else { return query }
        let terms = query.terms
        guard !terms.isEmpty else { return query }
        let allowed = Self.hiddenApps == nil ? nil : try await scopeOfPermittedText(withPictures: withPictures)?.entries
        guard allowed?.isEmpty != true else { return query }
        if try await wordIndex.withDictionary(among: allowed, in: self, { try $0(terms) }) { return query }
        try Task.checkCancellation()
        let changes = try await spelling.changes(in: query)
        try Task.checkCancellation()
        guard !changes.isEmpty else { return query }
        return try await wordIndex.withDictionary(among: allowed, in: self) { held in
            try SearchSpelling.firstCorrection(of: query, changes: changes, held: held)
        }
    }

    /// Finds moments by the words of their text, by app, or among the markers.
    ///
    /// Text is found by the words of an entry (a passage with its app and document
    /// description, or the description alone), across passages of the front window,
    /// and, when the semantic index is at work, by meaning. Each entry leads to the
    /// moments that showed it. The scores are combined for each such moment before
    /// pictures vote. A sentence opens at its first word inside the search.
    /// Other readings open at the last moment they were there. Pictures that the
    /// picture model takes to show what the query describes vote as a third order, each
    /// for the latest frame that shows it; pictures it is less sure of follow all of
    /// those, the likeliest first. A search by app alone
    /// or by period alone gives the latest frame of each stretch a window was in front. A
    /// search among the markers goes through them: each with the frame shown at its time, kept
    /// when the text of that moment holds every word.
    /// Each order gives as many as `orderLength`. With apps or a period, what falls inside
    /// them is worked out first (`scope(of:periods:withPictures:)`), each order ranks only that, and
    /// each result opens inside them.
    ///
    /// With people, the results are about them, and of three kinds. The interactions that
    /// list one of their handles are the system's own records. The stretches about those
    /// (`stretches(ofInteractionsWith:windows:period:own:)`) are tied to them by a record too. Then come two matches of a
    /// name, each marked as one (`SearchResult.nameMatch`): the stretches in which a window
    /// titled with a name of theirs was in front, in an app they have interactions in
    /// (`windows(titled:inApplicationsOf:)`), and the entries that hold the words of a name
    /// (`mentions(of:with:query:limit:)`), so that a search about a person finds what their
    /// name typed as words finds. Without words, the interactions and the titled windows
    /// are one order, the newest first, and the entries that hold a name another. With
    /// words, the words, the meaning and the pictures are searched within the stretches of
    /// both kinds, the interactions that the words name (the kind, the people and the
    /// group) are one more order, the newest first, and the entries that hold a name and
    /// are found by the words another. The orders are merged by their votes
    /// (`merging(_:)`); among equal votes the interactions come first and the entries that
    /// hold a name last. An interaction is shown with the frame of its moment when this Mac
    /// recorded it (`recordedFrames(at:)`).
    /// A recording can identify the app that played a sentence. It cannot identify
    /// a site.
    /// - Parameter related: Gives the entries closest in meaning to the query, best first and
    ///   as many as asked for, among the entries of the scope when there is one, as the
    ///   semantic index finds them. It runs while the scope is worked out and the words are
    ///   looked up, and is given the scope as a function to await once it needs it. Leave it
    ///   out to search by words alone.
    /// - Parameter pictures: Gives the recorded pictures most like what the query describes,
    ///   best first and as many as asked for, each with the latest frame inside the scope
    ///   that shows it, as the picture search finds them; it runs and is given the scope as
    ///   `related` is. Leave it out to search text alone.
    func search(
        _ query: SearchQuery, limit: Int = 300,
        related: (@concurrent @Sendable (_ limit: Int, _ scope: @escaping Scope) async throws -> [RelatedEntry])? = nil,
        pictures: (@concurrent @Sendable (_ limit: Int, _ scope: @escaping Scope) async throws -> [PictureMatch])? = nil
    ) async throws -> [SearchResult] {
        guard !query.isEmpty else { return [] }
        let terms = query.terms
        let isAboutPeople = !query.handles.isEmpty && !query.isLimitedToMarked
        // What ties moments to the people: the stretches about their interactions, by the
        // system's records, and the windows titled with a name of theirs, by the name alone.
        let own = query.handles.isEmpty ? [] : try ownHandles()
        var names: [PersonName] = []
        for person in query.people {
            for name in try self.names(of: person, own: own) where !names.contains(where: { $0.name == name.name }) { names.append(name) }
        }
        let about = try stretches(ofInteractionsWith: query.handles, windows: query.windows, period: query.period, own: own)
        let titled = try windows(titled: names.map(\.name), inApplicationsOf: query.handles)
        // Search periods include both limits. A frame at a call's or a window's
        // end already belongs to what followed it.
        let periods: [DateInterval]? = query.handles.isEmpty
            ? query.period.map { [$0] }
            : Self.merged(about + titled.map(\.stretch)).compactMap { stretch in
                guard stretch.start < stretch.end else { return nil }
                let period = DateInterval(start: stretch.start, end: Self.lastMoment(before: stretch.end))
                if let requested = query.period { return period.intersection(with: requested) }
                return period
            }
        var moments: [SearchMoment]
        var votes: [Double] = []
        var uncertain: [SearchMoment] = []
        var named: [InteractionRecord] = []
        var wordRule = WordIndexRule.automatic
        if query.isLimitedToMarked {
            moments = try await momentsAtMarkers(holding: terms, windows: query.windows, periods: periods, limit: limit)
        } else if terms.isEmpty, !query.handles.isEmpty {
            // The windows titled with a name stand among the interactions by their time. One
            // that a stretch about an interaction covers is shown by that interaction.
            let apart = titled.filter { window in
                !about.contains { $0.start < window.stretch.end && window.stretch.start < $0.end }
            }
            moments = apart.isEmpty ? [] : try latestFrameOfEachWindow(
                windows: query.windows, periods: query.period.map { [$0] }, limit: limit, among: apart.map(\.spanID)
            ).map { SearchMoment(place: .frame($0.frame), date: $0.date) }
            named = try interactions(with: query.handles, windows: query.windows, period: query.period, limit: limit)
        } else if terms.isEmpty {
            let frames = if Self.hiddenApps != nil, query.windows.isEmpty, let period = periods?.first, periods?.count == 1 {
                try await latestFrameOfEachWindow(in: period, limit: limit)
            } else {
                try latestFrameOfEachWindow(windows: query.windows, periods: periods, limit: limit)
            }
            moments = frames.map { SearchMoment(place: .frame($0.frame), date: $0.date) }
        } else {
            // The queries' vectors are made while the scope is worked out; the orders wait for it.
            // The closures are `@concurrent`, so that they start off the library's actor, which
            // is busy with the scope.
            let working = Task { try await self.scope(of: query, periods: periods, withPictures: pictures != nil) }
            // An agent's scope is worked out for its search alone, and stops with it. The user's
            // is kept for the next letter typed, and is finished.
            let isAgents = Self.hiddenApps != nil
            defer { if isAgents { working.cancel() } }
            let inside: Scope = { try await working.value }
            async let byMeaning = related?(Self.orderLength, inside) ?? []
            async let byPicture = pictures?(Self.orderLength, inside) ?? []
            let scope = try await withTaskCancellationHandler {
                try await working.value
            } onCancel: {
                if isAgents { working.cancel() }
            }
            let weights = try await weightsOfWords(in: scope, query: query, periods: periods, withPictures: pictures != nil)
            let wordSearch = try await wordIndex.entriesScored(
                rankedBy: terms, limit: Self.orderLength, seedLimit: Self.crossPassageSeedLimit,
                among: scope?.entries, weights: weights, recency: scope?.lastShown?.entries, in: self
            )
            wordRule = wordSearch.rule
            // Resolve the word matches while the query is being embedded.
            let crossMatches = try await crossPassageReadings(
                for: terms, requiredTermCount: wordSearch.requiredTermCount, seeds: wordSearch.rarestTermSeeds,
                in: scope, weights: weights
            )
            let textLimit = limit == 0 ? 0 : max(limit, Self.orderLength)
            let resolveLimit = related == nil && crossMatches.isEmpty ? limit : textLimit
            var cache = SearchCache()
            let wordMoments = try await rankedMoments(
                showing: wordSearch.rankedEntries,
                in: scope, windows: query.windows, periods: periods, limit: resolveLimit,
                cache: &cache
            )
            let crossMoments = try crossPassageMoments(
                of: crossMatches, windows: query.windows, periods: periods,
                cache: &cache
            )
            let relatedEntries = try await byMeaning
            let meaningEntries = Self.byScore(relatedEntries, lastShown: scope?.lastShown?.entries)
            let meaningScores = relatedEntries.map(\.score)
            let semMin = meaningScores.min() ?? 0
            let semMax = meaningScores.max() ?? 0
            // When semantic scores fill `orderLength` with spread, damped tail readings at
            // `place >= orderLength` fall strictly below `semFloor` and normalize to zero.
            let stopAtZeroTail = meaningEntries.count >= Self.orderLength
                && semMax > max(0, semMin)
                && (meaningEntries.last?.score ?? .infinity) <= max(0, semMin)
            let meaningMoments = try await rankedMoments(
                showing: meaningEntries.map { ($0.entryID, Double($0.score), 1.0) },
                in: scope, windows: query.windows, periods: periods, limit: resolveLimit,
                stopAtZeroTail: stopAtZeroTail,
                cache: &cache
            )
            let fusedText = Array(Self.fuseTextMoments(
                words: wordMoments, crossPassage: crossMoments, meaning: meaningMoments,
                meaningScores: meaningScores, matchedAllWords: wordSearch.matchedAll
            ).prefix(textLimit))
            // The cut can leave out an entry that matches by words too. Promoting
            // matches one edit short still admits every ordinary partial match.
            let meaningOnly = Set(fusedText.filter { !$0.isLexical }.compactMap(\.moment.entryID))
            let alsoByWords = try await wordIndex.entries(
                holding: terms.joined(separator: " "), asPrefix: true, among: Array(meaningOnly),
                rule: wordRule == .oneEdit ? .any : wordRule, in: self
            )
            let found = fusedText.map { item in
                var moment = item.moment
                moment.isFoundByMeaningAlone = !item.isLexical && moment.entryID.flatMap { alsoByWords[$0] } == nil
                return (moment: moment, votes: item.votes)
            }
            // A picture is shown where it was last seen inside the scope.
            let shown = try await byPicture.compactMap { match -> SearchMoment? in
                match.appearances.first.map {
                    SearchMoment(
                        place: .frame($0.frame), date: $0.frame.date, picture: FoundPicture(box: $0.box, probability: match.probability), isFoundByPicture: true
                    )
                }
            }
            let isSure = { (moment: SearchMoment) in (moment.picture?.probability ?? 0) >= Self.surePictureProbability }
            let placed = try await screensShowing(terms, rule: wordRule, instead: found.map(\.moment), periods: periods)
            let fused = Self.fusing(text: zip(placed, found).map { (moment: $0, votes: $1.votes) }, pictures: shown.filter(isSure))
            moments = fused.map(\.moment)
            votes = fused.map(\.votes)
            uncertain = Self.following(moments, with: shown.filter { !isSure($0) }.sorted { ($0.picture?.probability ?? 0) > ($1.picture?.probability ?? 0) })
            named = try interactions(with: query.handles, windows: query.windows, period: query.period, naming: terms, limit: Self.orderLength)
        }
        let mentions = isAboutPeople ? try await self.mentions(of: names, with: terms, query: query, limit: limit) : []
        // Lines are marked in the frame shown, wherever the words were found, and only
        // when the frame shows every word: a result that came in by meaning, or by some
        // of the words, would be marked at whichever common word it shares with the query.
        // A moment found by a name alone is marked at the name.
        var texts = terms.isEmpty ? [:] : try await recognizedText(
            ofFrames: (moments + mentions.map(\.moment)).compactMap(\.frame?.id), holdingEvery: terms, rule: wordRule
        )
        var nameWords: [Int64: [String]] = [:]
        if terms.isEmpty {
            for (name, found) in Dictionary(grouping: mentions, by: \.name) {
                let words = SearchQuery(text: name.name).terms
                for (frameID, text) in try await recognizedText(ofFrames: found.compactMap(\.moment.frame?.id), holdingEvery: words) where texts[frameID] == nil {
                    texts[frameID] = text
                    nameWords[frameID] = words
                }
            }
        }
        let marked = texts
        let markedTerms = nameWords
        var seen = Set<SearchResult.ID>()
        let result = { (moment: SearchMoment) -> SearchResult in
            let frameID = moment.frame?.id
            let match = frameID.flatMap { marked[$0] }
            let lines = match.flatMap { FrameContent($0.reading) }?.lines ?? []
            let words = frameID.flatMap { markedTerms[$0] } ?? terms
            let numbers = WordIndex.lines(holdingAnyOf: words, among: lines.map(\.text), rule: wordRule, edit: match?.edit ?? 0)
            var result = SearchResult(moment: moment, matches: numbers.map { lines[$0].box })
            result.reasons = Self.reasons(for: moment, marksLines: !result.matches.isEmpty)
            return result
        }
        var candidates: [SearchResult] = []
        var candidateVotes: [Double] = []
        for (place, moment) in moments.enumerated() {
            guard seen.insert(moment.id).inserted else { continue }
            var result = result(moment)
            // Within a stretch about an interaction the moment is tied to the people by a
            // record; within a window titled with a name, by the name.
            if !query.handles.isEmpty, !about.contains(where: { $0.start <= moment.date && moment.date < $0.end }),
               let window = titled.first(where: { $0.stretch.start <= moment.date && moment.date < $0.stretch.end }),
               let name = names.first(where: { $0.name == window.name }) {
                result.nameMatch = NameMatch(place: .windowTitle, name: name)
            }
            candidates.append(result)
            if place < votes.count { candidateVotes.append(votes[place]) }
        }
        if isAboutPeople {
            let shown = Array(named.prefix(limit))
            let frames = try recordedFrames(at: shown.map(\.date))
            var records = shown.map { SearchResult(interaction: $0, frame: frames[$0.date]) }
            var seenRecords = candidates
            if terms.isEmpty {
                // Without words nothing ranks the records and the titled windows but their time.
                records = (records + candidates).sorted { $0.date > $1.date }
                seenRecords = []
            }
            var held: [SearchResult] = []
            for mention in mentions {
                // Within a stretch about an interaction, a record ties the moment to the people,
                // and the name adds nothing; without words, the interaction itself shows the stretch.
                let isAbout = about.contains { $0.start <= mention.moment.date && mention.moment.date < $0.end }
                guard !(isAbout && terms.isEmpty), seen.insert(mention.moment.id).inserted else { continue }
                var result = result(mention.moment)
                if !isAbout {
                    let window = titled.first { $0.stretch.start <= mention.moment.date && mention.moment.date < $0.stretch.end }
                    let titleName = window.flatMap { window in names.first { $0.name == window.name } }
                    result.nameMatch = titleName.map { NameMatch(place: .windowTitle, name: $0) } ?? NameMatch(place: .text, name: mention.name)
                }
                held.append(result)
            }
            let byPlace = { (results: [SearchResult]) in results.enumerated().map { ($1, Self.vote(at: $0)) } }
            candidates = Self.merging([
                byPlace(records), seenRecords.isEmpty ? [] : Array(zip(seenRecords, candidateVotes)), byPlace(held),
            ])
        }
        // The same thing often stays on screen across many frames. The moments at markers are
        // all kept, each chosen on purpose, except that markers showing the same frame make one result.
        var results = terms.isEmpty || query.isLimitedToMarked ? Array(candidates.prefix(limit)) : Self.collapsing(candidates, limit: limit)
        // The pictures the model is less sure of come after everything else, beyond the limit.
        for moment in uncertain where seen.insert(moment.id).inserted {
            var result = SearchResult(moment: moment, matches: [])
            result.reasons = [.picture]
            results.append(result)
        }
        return results
    }

    /// Why a moment was found, where its frame does not mark the query's words: a picture,
    /// text matched by meaning alone, what was said, text the window held but did not show,
    /// or what played. Text on screen whose lines are marked needs no reason, nor a window's
    /// title, address or file, which the moment shows.
    nonisolated static func reasons(for moment: SearchMoment, marksLines: Bool) -> [SearchResult.MatchReason] {
        if moment.isFoundByPicture { return [.picture] }
        guard let source = moment.source else { return [] }
        var reasons: [SearchResult.MatchReason] = []
        if moment.isFoundByMeaningAlone { reasons.append(.similarWording) }
        switch source {
        case .transcription: reasons.append(.speech)
        case .accessibility where !marksLines: reasons.append(.hiddenWindowText)
        case .nowPlaying: reasons.append(.nowPlaying)
        case .accessibility, .recognition, .window: break
        }
        return reasons
    }

    /// Where each reading was read, by reading.
    private func sources(ofReadings readingIDs: [Int64]) throws -> [Int64: TextReading.Source] {
        guard !readingIDs.isEmpty else { return [:] }
        return Dictionary(uniqueKeysWithValues: try database.query(
            "SELECT reading.id, reading.source FROM json_each(?) AS asked JOIN reading ON reading.id = asked.value", [Self.jsonArray(readingIDs)]
        ) { ($0.integer(0), TextReading.Source(rawValue: $0.text(1))) }.compactMap { id, source in source.map { (id, $0) } })
    }

    /// The moments whose text holds a name, best first, each with the name: the entries that
    /// the word index finds for the words of the name with the words of the query after
    /// them, as it would were the name typed before the query, kept when they hold every
    /// word of the name. Each name is an order, and the orders are merged as any others
    /// (`order(of:)`). The apps, sites and period of the query hold; the stretches about
    /// the people do not, since a name can stand in any text.
    private func mentions(
        of names: [PersonName], with terms: [String], query: SearchQuery, limit: Int
    ) async throws -> [(moment: SearchMoment, name: PersonName)] {
        guard !names.isEmpty else { return [] }
        let periods = query.period.map { [$0] }
        let scope = try await self.scope(of: query, periods: periods, withPictures: false)
        let weights = try await weightsOfWords(in: scope, query: query, periods: periods, withPictures: false)
        var orders: [[Int64]] = []
        var nameOfEntry: [Int64: PersonName] = [:]
        for name in names {
            let words = SearchQuery(text: name.name).terms
            var entries = try await wordIndex.entries(
                rankedBy: words + terms, limit: Self.orderLength, among: scope?.entries, weights: weights, recency: scope?.lastShown?.entries, in: self
            )
            for word in words where !entries.isEmpty {
                let holding = try await wordIndex.entries(holding: word, asPrefix: false, among: entries, in: self)
                entries = entries.filter { holding[$0] != nil }
            }
            orders.append(entries)
            for entry in entries where nameOfEntry[entry] == nil { nameOfEntry[entry] = name }
        }
        let order = Self.order(of: orders)
        var cache = SearchCache()
        let readings = try await rankedMoments(
            showing: order.map { ($0.identifier, $0.votes, 1.0) }, in: scope, windows: query.windows, periods: periods, limit: limit, cache: &cache
        )
        return readings.compactMap { reading in nameOfEntry[reading.entryID].map { (reading.moment, $0) } }
    }

    /// Which of the interactions' values hold every word of a query, in the order given: the
    /// words of what the interaction is (`InteractionValue.title`: the kind and the people)
    /// and the name of its group, each word of the query begun as a search begins it.
    nonisolated static func values(_ values: [InteractionValue], naming terms: [String]) -> [Int] {
        // One line each: the matcher takes the texts as lines.
        let texts = values.map { [$0.title, $0.groupName].compactMap(\.self).joined(separator: " ").components(separatedBy: .newlines).joined(separator: " ") }
        var holding = Set(texts.indices)
        for term in terms where !holding.isEmpty {
            holding.formIntersection(WordIndex.lines(holdingAnyOf: [term], among: texts))
        }
        return values.indices.filter(holding.contains)
    }

    /// Orders of results in one, by reciprocal rank fusion as the orders of entries are
    /// merged (`order(of:)`): a result has the votes given with it, and one that several
    /// orders hold has the votes of each. Among equal votes, what arrived first comes
    /// first: an earlier order before a later one, and inside an order by position.
    nonisolated static func merging(_ orders: [[(result: SearchResult, votes: Double)]]) -> [SearchResult] {
        var votes: [SearchResult.ID: Double] = [:]
        var arrivals: [SearchResult] = []
        for order in orders {
            for (result, vote) in order {
                if votes[result.id] == nil { arrivals.append(result) }
                votes[result.id, default: 0] += vote
            }
        }
        // The sort is stable, so equal votes keep the order of arrival.
        return arrivals.sorted { (votes[$0.id] ?? 0) > (votes[$1.id] ?? 0) }
    }

    /// Results with one for each thing to find: a result that looks like one of the last
    /// `lookAlikeLookback` kept is put among that one's `others` instead of beside it, in
    /// the order the results come. Two pictures are two things to find, however alike the
    /// windows around them, so a result that a picture led to is always kept, and so is an
    /// interaction, which is a thing to find of its own.
    /// - Parameter limit: How many results are kept; what comes after is left out.
    nonisolated static func collapsing(_ candidates: [SearchResult], limit: Int = .max) -> [SearchResult] {
        var results: [SearchResult] = []
        for candidate in candidates {
            var candidate = candidate
            let others = candidate.others
            candidate.others = []
            let lead = candidate.isFoundByPicture || candidate.interaction != nil ? nil : results.indices.suffix(lookAlikeLookback).last { place in
                results[place].showsSameWindow(shortlyBeside: candidate)
                    || results[place].hasMatchOfSameSize(as: candidate)
                    || results[place].others.contains { $0.showsSameWindow(shortlyBeside: candidate) }
            }
            if let lead {
                results[lead].others += [candidate] + others
            } else if results.count < limit {
                candidate.others = others
                results.append(candidate)
            }
        }
        return results
    }

    /// Merges the entries found for each name. Each order votes by position alone
    /// (reciprocal rank fusion), so an entry found by several names can rise above one
    /// found by a single name. Equal votes keep the order of arrival.
    /// - Returns: The identifiers, the most votes first, each with its votes.
    nonisolated static func order(of orders: [[Int64]]) -> [(identifier: Int64, votes: Double)] {
        var votes: [Int64: Double] = [:]
        var arrivals: [Int64] = []
        for order in orders {
            for (position, identifier) in order.enumerated() {
                if votes[identifier] == nil { arrivals.append(identifier) }
                votes[identifier, default: 0] += vote(at: position)
            }
        }
        // The sort is stable, so equal votes keep the order of arrival.
        return arrivals.map { ($0, votes[$0] ?? 0) }.sorted { $0.votes > $1.votes }
    }

    /// The entries found by meaning, best first. Entries with the same text are equally close.
    /// - Parameter lastShown: When given, it says which of two such entries comes first.
    nonisolated private static func byScore(_ related: [RelatedEntry], lastShown: Recency?) -> [RelatedEntry] {
        guard let lastShown else { return related }
        return related.sorted { $0.score != $1.score ? $0.score > $1.score : lastShown[$0.entryID] > lastShown[$1.entryID] }
    }

    /// A moment resolved from one retrieval channel with its effective channel score and coverage.
    private nonisolated struct ScoredMoment: Sendable {
        let entryID: Int64
        let score: Double
        let coverage: Double
        var moment: SearchMoment
    }

    /// Words, matches across passages and meaning can all lead to the same reading.
    /// Remember misses too, for the duration of this search in its scope.
    private nonisolated struct SearchCache {
        var checkedReadings: Set<Int64> = []
        var moments: [Int64: SearchMoment] = [:]
        var checkedEntries: Set<Int64> = []
        var passages: [Int64: Int64] = [:]
    }

    private func resolveReadings(_ identifiers: [Int64], windows: WindowCondition, periods: [DateInterval]?, cache: inout SearchCache) throws {
        let missing = identifiers.filter { cache.checkedReadings.insert($0).inserted }
        guard !missing.isEmpty else { return }
        cache.moments.merge(try moments(of: missing, windows: windows, periods: periods)) { _, new in new }
    }

    private func resolvePassages(_ entries: [Int64], cache: inout SearchCache) throws {
        let missing = entries.filter { cache.checkedEntries.insert($0).inserted }
        guard !missing.isEmpty else { return }
        cache.passages.merge(try passages(ofEntries: missing)) { _, new in new }
    }

    /// A multi-passage reading whose front-window passages together hold every required query
    /// word across multiple passages (no single passage holding them all), scored by
    /// MaxP-per-term BM25 (Callan, 1994; Dai and Callan, 2019).
    private nonisolated struct CrossPassageMatch: Sendable {
        let readingID: Int64
        let entryID: Int64
        let entryIDs: [Int64]
        let score: Float
        let source: TextReading.Source
    }

    /// Finds multi-passage front-window readings that hold every required query word across
    /// multiple passages (excluding readings where a single passage already holds every word),
    /// seeded from the rarest query term and scored by MaxP-per-term BM25. For scrolled
    /// `.accessibility` readings, terms must co-occur within a local viewport window of
    /// `crossPassageWindowSpan + 1` consecutive passages.
    private func crossPassageReadings(
        for terms: [String], requiredTermCount: Int, seeds: [Int64], in scope: SearchScope?, weights: IdentifierSet?
    ) async throws -> [CrossPassageMatch] {
        guard requiredTermCount >= 2, !seeds.isEmpty else { return [] }
        let candidates = try candidateMultiPassageReadings(from: seeds, in: scope)
        guard !candidates.isEmpty else { return [] }
        let uniqueEntries = Array(Set(candidates.flatMap { $0.passages.map(\.entryID) }))
        let scored = try await wordIndex.termScores(for: terms, requiredTermCount: requiredTermCount, among: uniqueEntries, weights: weights, in: self)
        guard scored.termCount >= 2 else { return [] }
        let entryIndex = Dictionary(uniqueKeysWithValues: uniqueEntries.enumerated().map { ($1, $0) })
        let lastShown = scope?.lastShown?.readings

        func bestWindow(in slice: ArraySlice<(position: Int, entryID: Int64)>) -> (score: Float, entryID: Int64, entryIDs: [Int64])? {
            var bestPerTerm = [Float](repeating: 0, count: scored.termCount)
            var bestEntryForTerm = [(position: Int, entryID: Int64)](repeating: (0, 0), count: scored.termCount)
            var bestOther: Float = 0
            for passage in slice {
                guard let slot = entryIndex[passage.entryID] else { continue }
                let base = slot * scored.termCount
                let other = scored.other[slot]
                if other > bestOther { bestOther = other }
                for term in 0..<scored.termCount {
                    let score = scored.terms[base + term]
                    if score > bestPerTerm[term] {
                        bestPerTerm[term] = score
                        bestEntryForTerm[term] = passage
                    }
                }
            }
            guard bestPerTerm.allSatisfy({ $0 > 0 }) else { return nil }
            let totalScore = bestPerTerm.reduce(0, +) + bestOther
            var seenEntries = Set<Int64>()
            let orderedWinners = bestEntryForTerm.sorted { $0.position < $1.position }.compactMap { winner -> Int64? in
                seenEntries.insert(winner.entryID).inserted ? winner.entryID : nil
            }
            guard orderedWinners.count >= 2 else { return nil }
            var leadEntry = orderedWinners[0]
            var leadSum: Float = -1
            for entryID in orderedWinners {
                guard let slot = entryIndex[entryID] else { continue }
                let base = slot * scored.termCount
                var sum = scored.other[slot]
                for term in 0..<scored.termCount { sum += scored.terms[base + term] }
                if sum > leadSum {
                    leadSum = sum
                    leadEntry = entryID
                }
            }
            return (totalScore, leadEntry, orderedWinners)
        }

        var matches: [CrossPassageMatch] = []
        for candidate in candidates {
            var singlePassageHeldAll = false
            for passage in candidate.passages {
                guard let slot = entryIndex[passage.entryID] else { continue }
                let base = slot * scored.termCount
                if (0..<scored.termCount).allSatisfy({ scored.terms[base + $0] > 0 }) {
                    singlePassageHeldAll = true
                    break
                }
            }
            guard !singlePassageHeldAll else { continue }
            let chosen: (score: Float, entryID: Int64, entryIDs: [Int64])?
            if candidate.source != .accessibility {
                chosen = bestWindow(in: candidate.passages[...])
            } else {
                var best: (score: Float, entryID: Int64, entryIDs: [Int64])?
                var end = 0
                var previousEnd = -1
                for start in candidate.passages.indices {
                    let limitPosition = candidate.passages[start].position + Self.crossPassageWindowSpan
                    while end < candidate.passages.count, candidate.passages[end].position <= limitPosition {
                        end += 1
                    }
                    if end > previousEnd, end - start >= 2, let window = bestWindow(in: candidate.passages[start..<end]) {
                        if best == nil || window.score > best!.score { best = window }
                    }
                    previousEnd = end
                    if end == candidate.passages.count { break }
                }
                chosen = best
            }
            guard let chosen else { continue }
            matches.append(CrossPassageMatch(
                readingID: candidate.readingID, entryID: chosen.entryID, entryIDs: chosen.entryIDs,
                score: chosen.score, source: candidate.source
            ))
        }
        matches.sort { first, second in
            if first.score != second.score { return first.score > second.score }
            let firstVisible = first.source != .accessibility
            let secondVisible = second.source != .accessibility
            if firstVisible != secondVisible { return firstVisible }
            if let lastShown, lastShown[first.readingID] != lastShown[second.readingID] {
                return lastShown[first.readingID] > lastShown[second.readingID]
            }
            return first.readingID > second.readingID
        }
        return Array(matches.prefix(Self.orderLength))
    }

    /// Reads candidate multi-passage front-window readings containing any of `seeds`,
    /// synchronously so `readingScope` is never held across a suspension point. For
    /// `.accessibility` readings, fetches only passages within `crossPassageWindowSpan` of
    /// the reading's seed positions so long scrolled documents stay bounded.
    private func candidateMultiPassageReadings(
        from seeds: [Int64], in scope: SearchScope?
    ) throws -> [(readingID: Int64, source: TextReading.Source, passages: [(position: Int, entryID: Int64)])] {
        guard !seeds.isEmpty else { return [] }
        if let scope {
            readingScope.readings = scope.readings
            readingScope.lastShown = scope.lastShown?.readings ?? Recency()
        }
        defer {
            readingScope.readings = IdentifierSet()
            readingScope.lastShown = Recency()
        }
        let scopeFilter = scope == nil ? "" : "AND readingIsInScope(use.readingID)"
        // An excluded app may have shown a reading first. Break ties before the cut.
        let latest = scope?.lastShown == nil ? "use.readingID" : "readingRecency(use.readingID)"
        let candidates = try database.query(
            """
            SELECT use.readingID, reading.source, GROUP_CONCAT(DISTINCT use.position) FROM (
                \(EntryUseIndex.eachPart {
                    "SELECT hit.key AS seedRank, use.readingID AS readingID, use.position AS position FROM json_each(?1) AS hit JOIN \($0) AS use ON use.entryID = hit.value WHERE use.isBehind = 0 \(scopeFilter)"
                })
            ) AS use
            JOIN reading ON reading.id = use.readingID
            WHERE EXISTS (
                SELECT 1 FROM readingPassage AS second
                WHERE second.readingID = use.readingID AND second.position = 1 AND second.part = ?4 AND second.entryID IS NOT NULL
            )
            GROUP BY use.readingID
            ORDER BY (reading.source = ?2), MIN(use.seedRank), \(latest) DESC
            LIMIT ?3
            """,
            [Self.jsonArray(seeds), TextReading.Source.accessibility.rawValue, Self.crossPassageReadingLimit, TextReading.Part.frontWindow.rawValue]
        ) { row -> (readingID: Int64, source: TextReading.Source, seedPositions: [Int]) in
            let positions = row.optionalText(2)?.split(separator: ",").compactMap { Int($0) }.sorted() ?? []
            return (row.integer(0), TextReading.Source(rawValue: row.text(1)) ?? .recognition, positions)
        }
        guard !candidates.isEmpty else { return [] }
        var ranges: [String] = []
        for candidate in candidates {
            if candidate.source != .accessibility {
                ranges.append("[\(candidate.readingID),0,\(Int64.max)]")
                continue
            }
            var merged: [(lo: Int, hi: Int)] = []
            for position in candidate.seedPositions {
                let lo = max(0, position - Self.crossPassageWindowSpan)
                let hi = position + Self.crossPassageWindowSpan
                if let last = merged.last, lo <= last.hi + 1 {
                    merged[merged.count - 1].hi = max(last.hi, hi)
                } else {
                    if merged.count >= Self.crossPassageMaxSeedWindows { break }
                    merged.append((lo, hi))
                }
            }
            for interval in merged {
                ranges.append("[\(candidate.readingID),\(interval.lo),\(interval.hi)]")
            }
        }
        guard !ranges.isEmpty else { return [] }
        let rows = try database.query(
            """
            SELECT use.readingID, use.position, use.entryID FROM json_each(?1) AS asked
            JOIN readingPassage AS use
                ON use.readingID = json_extract(asked.value, '$[0]')
                AND use.position BETWEEN json_extract(asked.value, '$[1]') AND json_extract(asked.value, '$[2]')
            WHERE use.part = ?2 AND use.entryID IS NOT NULL
            ORDER BY use.readingID, use.position
            """,
            ["[" + ranges.joined(separator: ",") + "]", TextReading.Part.frontWindow.rawValue]
        ) { (readingID: $0.integer(0), position: Int($0.integer(1)), entryID: $0.integer(2)) }
        var byReading: [Int64: [(position: Int, entryID: Int64)]] = [:]
        for row in rows {
            if scope?.entries.contains(row.entryID) == false { continue }
            byReading[row.readingID, default: []].append((row.position, row.entryID))
        }
        return candidates.compactMap { candidate in
            guard let passages = byReading[candidate.readingID], passages.count >= 2 else { return nil }
            return (candidate.readingID, candidate.source, passages)
        }
    }

    /// Only the passages that supplied the winning terms go to the reranker.
    private func crossPassageMoments(
        of matches: [CrossPassageMatch], windows: WindowCondition, periods: [DateInterval]?, cache: inout SearchCache
    ) throws -> [ScoredMoment] {
        try resolveReadings(matches.map(\.readingID), windows: windows, periods: periods, cache: &cache)
        try resolvePassages(matches.map(\.entryID), cache: &cache)
        return matches.compactMap { match in
            guard var moment = cache.moments[match.readingID] else { return nil }
            moment.entryID = match.entryID
            moment.passageID = cache.passages[match.entryID]
            moment.crossPassageEntryIDs = match.entryIDs
            return ScoredMoment(entryID: match.entryID, score: Double(match.score), coverage: 1, moment: moment)
        }
    }

    /// Combines lexical (single-passage and cross-passage, visible and all sources) and semantic
    /// evidence at the moment level via equal-weight Convex Combination (`alpha = 0.5`) with
    /// empirical Min-Max semantic normalization (Bruch, Gai and Ingber, ACM TOIS 2023), returning
    /// moments in fused order with calibrated votes for picture fusion (`fusing(text:pictures:)`).
    nonisolated private static func fuseTextMoments(
        words: [ScoredMoment], crossPassage: [ScoredMoment], meaning: [ScoredMoment],
        meaningScores: [Float], matchedAllWords: Bool
    ) -> [(moment: SearchMoment, votes: Double, isLexical: Bool)] {
        struct Evidence {
            var lexMoment: SearchMoment?
            var lexVisible = false
            var lexChosenScore = -Double.infinity
            var semMoment: SearchMoment?
            var semVisible = false
            var semChosenScore = -Double.infinity
            var pAll: Double = 0
            var pVis: Double = 0
            var cAll: Double = 0
            var cVis: Double = 0
            var coverage: Double = 0
            var sem: Double? = nil
            let arrival: Int

            var isLexical: Bool { lexMoment != nil }
        }
        let isVisible = { (moment: SearchMoment) in moment.source != .accessibility }
        var byID: [SearchResult.ID: Evidence] = [:]
        var order: [SearchResult.ID] = []
        for item in words {
            let id = item.moment.id
            let vis = isVisible(item.moment)
            if var existing = byID[id] {
                existing.pAll = max(existing.pAll, item.score)
                if vis { existing.pVis = max(existing.pVis, item.score) }
                existing.coverage = max(existing.coverage, item.coverage)
                if (!existing.lexVisible && vis) || (existing.lexVisible == vis && item.score > existing.lexChosenScore) {
                    existing.lexMoment = item.moment
                    existing.lexVisible = vis
                    existing.lexChosenScore = item.score
                }
                byID[id] = existing
            } else {
                byID[id] = Evidence(
                    lexMoment: item.moment, lexVisible: vis, lexChosenScore: item.score,
                    pAll: item.score, pVis: vis ? item.score : 0, coverage: item.coverage, arrival: order.count
                )
                order.append(id)
            }
        }
        for item in crossPassage {
            let id = item.moment.id
            let vis = isVisible(item.moment)
            if var existing = byID[id] {
                let hadCross = existing.cAll > 0
                existing.cAll = max(existing.cAll, item.score)
                if vis { existing.cVis = max(existing.cVis, item.score) }
                existing.coverage = max(existing.coverage, 1.0)
                let replacesLex: Bool
                if existing.lexMoment == nil {
                    replacesLex = true
                } else if !matchedAllWords {
                    replacesLex = !hadCross || (!existing.lexVisible && vis) || (existing.lexVisible == vis && item.score > existing.lexChosenScore)
                } else {
                    replacesLex = (!existing.lexVisible && vis) || (existing.lexVisible == vis && existing.pAll == 0 && item.score > existing.lexChosenScore)
                }
                if replacesLex {
                    existing.lexMoment = item.moment
                    existing.lexVisible = vis
                    existing.lexChosenScore = item.score
                }
                byID[id] = existing
            } else {
                byID[id] = Evidence(
                    lexMoment: item.moment, lexVisible: vis, lexChosenScore: item.score,
                    cAll: item.score, cVis: vis ? item.score : 0, coverage: 1.0, arrival: order.count
                )
                order.append(id)
            }
        }
        for item in meaning {
            let id = item.moment.id
            let vis = isVisible(item.moment)
            if var existing = byID[id] {
                existing.sem = max(existing.sem ?? -.infinity, item.score)
                // Keep the highest-cosine semantic passage, breaking only exact ties in favor
                // of visible text so an off-screen semantic match is never replaced by a weaker
                // on-screen passage.
                if existing.semMoment == nil || item.score > existing.semChosenScore
                    || (item.score == existing.semChosenScore && !existing.semVisible && vis) {
                    existing.semMoment = item.moment
                    existing.semVisible = vis
                    existing.semChosenScore = item.score
                }
                byID[id] = existing
            } else {
                byID[id] = Evidence(
                    semMoment: item.moment, semVisible: vis, semChosenScore: item.score,
                    sem: item.score, arrival: order.count
                )
                order.append(id)
            }
        }
        guard !order.isEmpty else { return [] }

        let hasCross = !crossPassage.isEmpty
        var maxPAll = 0.0, maxRAll = 0.0, maxPVis = 0.0, maxRVis = 0.0
        var maxWordCoverage = 0.0
        for id in order {
            let e = byID[id]!
            maxPAll = max(maxPAll, e.pAll)
            maxPVis = max(maxPVis, e.pVis)
            // When single-passage matched every word, never let cross-passage inflate a moment
            // that already matched inside one passage.
            let rAll = matchedAllWords && e.pAll > 0 ? e.pAll : max(e.pAll, e.cAll)
            let rVis = matchedAllWords && e.pVis > 0 ? e.pVis : max(e.pVis, e.cVis)
            maxRAll = max(maxRAll, rAll)
            maxRVis = max(maxRVis, rVis)
            if e.pAll > 0 { maxWordCoverage = max(maxWordCoverage, e.coverage) }
        }
        var sAllMap: [SearchResult.ID: Double] = [:]
        var sVisMap: [SearchResult.ID: Double] = [:]
        var maxSAll = 0.0, maxSVis = 0.0
        for id in order {
            let e = byID[id]!
            let rAll = matchedAllWords && e.pAll > 0 ? e.pAll : max(e.pAll, e.cAll)
            let rVis = matchedAllWords && e.pVis > 0 ? e.pVis : max(e.pVis, e.cVis)
            let sAll: Double = if maxRAll == 0 {
                0
            } else if matchedAllWords && maxPAll > 0 && hasCross {
                0.5 * (e.pAll / maxPAll) + 0.5 * (rAll / maxRAll)
            } else {
                rAll / maxRAll
            }
            let sVis: Double = if maxRVis == 0 {
                0
            } else if matchedAllWords && maxPVis > 0 && hasCross {
                0.5 * (e.pVis / maxPVis) + 0.5 * (rVis / maxRVis)
            } else {
                rVis / maxRVis
            }
            sAllMap[id] = sAll
            sVisMap[id] = sVis
            maxSAll = max(maxSAll, sAll)
            maxSVis = max(maxSVis, sVis)
        }

        let hasMeaning = !meaningScores.isEmpty
        let fullSemanticOrder = meaningScores.count >= Self.orderLength
        let semFloor = fullSemanticOrder ? max(0.0, Double(meaningScores.min() ?? 0)) : 0.0
        let semCeiling = fullSemanticOrder ? Double(meaningScores.max() ?? 1) : max(1.0, Double(meaningScores.max() ?? 1))
        let semSpan = semCeiling - semFloor

        var lexScore: [SearchResult.ID: Double] = [:]
        var normSemMap: [SearchResult.ID: Double] = [:]
        var combinedScore: [SearchResult.ID: Double] = [:]
        for id in order {
            let e = byID[id]!
            let rawLex: Double
            if maxSAll == 0 {
                rawLex = 0
            } else if maxSVis > 0 {
                rawLex = 0.5 * ((sAllMap[id] ?? 0) / maxSAll) + 0.5 * ((sVisMap[id] ?? 0) / maxSVis)
            } else {
                rawLex = (sAllMap[id] ?? 0) / maxSAll
            }
            // In disjunctive fallback, scale partial-word matches uniformly by `maxWordCoverage`
            // so stopword-only fallback yields to meaning without distorting BM25 order.
            let lexScale = matchedAllWords || e.cAll > 0 ? 1.0 : maxWordCoverage
            let normLex = rawLex * lexScale
            let normSem = e.sem.map { semSpan > 0 ? max(0.0, ($0 - semFloor) / semSpan) : ($0 > 0 ? 1.0 : 0.0) } ?? 0.0
            lexScore[id] = normLex
            normSemMap[id] = normSem
            combinedScore[id] = hasMeaning ? 0.5 * normLex + 0.5 * normSem : normLex
        }

        let sortedIDs = order.sorted { first, second in
            let firstScore = combinedScore[first] ?? 0, secondScore = combinedScore[second] ?? 0
            if firstScore != secondScore { return firstScore > secondScore }
            let firstEvidence = byID[first]!, secondEvidence = byID[second]!
            if firstEvidence.isLexical != secondEvidence.isLexical { return firstEvidence.isLexical }
            return firstEvidence.arrival < secondEvidence.arrival
        }
        let lexRanked = order.filter { byID[$0]!.isLexical }.sorted { first, second in
            let a = lexScore[first] ?? 0, b = lexScore[second] ?? 0
            return a != b ? a > b : byID[first]!.arrival < byID[second]!.arrival
        }
        let semRanked = order.filter { byID[$0]!.sem != nil }.sorted { first, second in
            let a = byID[first]!.sem ?? -.infinity, b = byID[second]!.sem ?? -.infinity
            return a != b ? a > b : byID[first]!.arrival < byID[second]!.arrival
        }
        let lexRank = Dictionary(uniqueKeysWithValues: lexRanked.enumerated().map { ($1, $0) })
        let semRank = Dictionary(uniqueKeysWithValues: semRanked.enumerated().map { ($1, $0) })
        return sortedIDs.map { id in
            let e = byID[id]!
            let votes = (lexRank[id].map(Self.vote(at:)) ?? 0) + (semRank[id].map(Self.vote(at:)) ?? 0)
            let chosen: SearchMoment
            if let lex = e.lexMoment {
                if !matchedAllWords, e.cAll == 0, let sem = e.semMoment, (normSemMap[id] ?? 0) > (lexScore[id] ?? 0) {
                    chosen = sem
                } else {
                    chosen = lex
                }
            } else {
                chosen = e.semMoment!
            }
            return (moment: chosen, votes: votes, isLexical: e.isLexical)
        }
    }

    /// The vote of one order for what stands at `position` in it, counted from zero.
    nonisolated static func vote(at position: Int) -> Double {
        1 / Double(fusionOffset + position + 1)
    }

    /// Puts the moments found by text and the moments of pictures in one order.
    ///
    /// The pictures vote by position as one order, like words and meaning each do. A
    /// moment has one vote from them, at the place of the best picture it shows, however
    /// many of the pictures it shows. Overlapping regions of one screen are stored as
    /// several pictures, and a vote for each would count the same evidence again and
    /// lift the moment above what two orders of text agree on. A moment found by text
    /// has its votes from words and meaning, and never more than the moment before
    /// it, so that text alone keeps the order it came in. A moment that both found has the
    /// votes of both and keeps the picture; the picture led to it when its vote is the
    /// larger. A sentence and the picture shown with it are distinct moments.
    /// - Parameters:
    ///   - text: The moments found by text, best first, each with its votes from the text orders.
    ///   - pictures: The moments of the pictures, best first. A moment may come more than once.
    /// - Returns: The moments, best first, each with its votes.
    nonisolated static func fusing(text: [(moment: SearchMoment, votes: Double)], pictures: [SearchMoment]) -> [(moment: SearchMoment, votes: Double)] {
        var moments: [SearchMoment] = []
        var votes: [Double] = []
        var places: [SearchResult.ID: Int] = [:]
        var ceiling = Double.infinity
        for found in text where places[found.moment.id] == nil {
            ceiling = min(ceiling, found.votes)
            places[found.moment.id] = moments.count
            moments.append(found.moment)
            votes.append(ceiling)
        }
        var voted = Set<SearchResult.ID>()
        for picture in pictures where voted.insert(picture.id).inserted {
            let vote = vote(at: voted.count - 1)
            if let place = places[picture.id] {
                moments[place].picture = picture.picture
                moments[place].isFoundByPicture = vote > votes[place]
                votes[place] += vote
            } else {
                places[picture.id] = moments.count
                moments.append(picture)
                votes.append(vote)
            }
        }
        // Equal votes keep the order of arrival: text before pictures.
        return moments.indices.sorted { votes[$0] != votes[$1] ? votes[$0] > votes[$1] : $0 < $1 }.map { (moments[$0], votes[$0]) }
    }

    /// Those of `others` whose identities are not among `moments` and differ from each other.
    nonisolated static func following<Match: Identifiable>(_ moments: [Match], with others: [Match]) -> [Match] {
        var seen = Set(moments.map(\.id))
        return others.filter { seen.insert($0.id).inserted }
    }

    /// The readings that show the entries, in the order of the best entry each shows.
    ///
    /// A reading shows an entry when it holds the entry's passage in the entry's document,
    /// or is the description that the entry is by itself. An entry that many readings show
    /// brings in the latest of them first, and those in
    /// which it stood in front before those in which it stood behind. Each further reading
    /// of the same entry stands one place lower, so that the next entries are reached
    /// before the hundredth moment of the first.
    /// - Parameter scope: When given, only its readings count, and only they take places. The
    ///   latest reading is the one shown last in it, when it says so, and else the one that
    ///   was first stored last.
    /// - Returns: The first viewable moments in reading order, each with its best entry.
    private func rankedMoments(
        showing entries: [(id: Int64, score: Double, coverage: Double)], in scope: SearchScope?,
        windows: WindowCondition, periods: [DateInterval]?, limit: Int, stopAtZeroTail: Bool = false, cache: inout SearchCache
    ) async throws -> [ScoredMoment] {
        guard !entries.isEmpty, limit > 0 else { return [] }
        let entryIDs = entries.map(\.id)
        // Every reading of every entry, by the entry's place, then in front before behind, then the latest.
        let uses = scope?.lastShown != nil ? try await usesInParts(of: entryIDs) : try database.query(
            """
            \(EntryUseIndex.eachPart { "SELECT hit.key AS place, use.readingID AS readingID, use.isBehind AS isBehind FROM json_each(?1) AS hit JOIN \($0) AS use ON use.entryID = hit.value" })
            UNION ALL
            SELECT hit.key, entry.descriptionID, 0 FROM json_each(?1) AS hit JOIN entry ON entry.id = hit.value
            WHERE entry.passageID IS NULL
            ORDER BY place, isBehind, readingID DESC
            """,
            [Self.jsonArray(entryIDs)]
        ) { (entry: Int($0.integer(0)), reading: $0.integer(1), isBehind: $0.integer(2)) }
        // Ordered off the library, which a common entry's many readings would hold.
        let ranked = await Self.rank(uses, in: scope)
        // Readings in an unfinished movie can fill a page before any can be viewed.
        // Keep the same order and resolve each reading once. Grow small pages after
        // misses so a long run of unavailable readings takes few round trips.
        var remaining = stopAtZeroTail ? ranked.prefix { $0.value.place < entries.count } : ranked[...]
        var pageSize = limit
        var found: [ScoredMoment] = []
        // Two readings of one frame are one moment once the orders are merged, and take one place.
        var counted: Set<SearchResult.ID> = []
        while !remaining.isEmpty, counted.count < limit {
            try Task.checkCancellation()
            let page = remaining.prefix(pageSize)
            try resolveReadings(page.map(\.key), windows: windows, periods: periods, cache: &cache)
            for reading in page {
                guard let moment = cache.moments[reading.key] else { continue }
                let entryIndex = reading.value.entry
                let place = reading.value.place
                let base = entries[entryIndex]
                let effectiveScore: Double
                if place == entryIndex {
                    effectiveScore = base.score
                } else if place < entries.count {
                    effectiveScore = min(base.score, entries[place].score)
                } else {
                    let tail = min(base.score, entries[entries.count - 1].score)
                    let factor = Double(Self.fusionOffset) / Double(Self.fusionOffset + place - entries.count + 1)
                    effectiveScore = tail >= 0 ? tail * factor : tail / factor
                }
                found.append(ScoredMoment(entryID: base.id, score: effectiveScore, coverage: base.coverage, moment: moment))
                counted.insert(moment.id)
                if counted.count == limit { break }
            }
            remaining = remaining.dropFirst(page.count)
            if pageSize < Self.orderLength { pageSize = min(pageSize * 2, Self.orderLength) }
        }
        try resolvePassages(found.map(\.entryID), cache: &cache)
        for index in found.indices {
            let entry = found[index].entryID
            found[index].moment.entryID = entry
            found[index].moment.passageID = cache.passages[entry]
        }
        return found
    }

    /// The readings of the entries, each once at the best place it takes, in order: by the
    /// entry's place and that of the reading in it, then the latest.
    @concurrent nonisolated private static func rank(
        _ uses: [(entry: Int, reading: Int64, isBehind: Int64)], in scope: SearchScope?
    ) async -> [(key: Int64, value: (place: Int, entry: Int))] {
        var uses = uses
        if let scope { uses.removeAll { !scope.readings.contains($0.reading) } }
        let lastShown = scope?.lastShown?.readings
        func isLater(_ reading: Int64, than other: Int64) -> Bool {
            if let lastShown, lastShown[reading] != lastShown[other] { return lastShown[reading] > lastShown[other] }
            return reading > other
        }
        if lastShown != nil {
            uses.sort { ($0.entry, $0.isBehind) != ($1.entry, $1.isBehind) ? ($0.entry, $0.isBehind) < ($1.entry, $1.isBehind) : isLater($0.reading, than: $1.reading) }
        }
        var best: [Int64: (place: Int, entry: Int)] = [:]
        var entry = -1
        var further = 0
        for use in uses {
            further = use.entry == entry ? further + 1 : 0
            entry = use.entry
            let place = use.entry + further
            let held = best[use.reading] ?? (place, use.entry)
            best[use.reading] = (min(held.place, place), min(held.entry, use.entry))
        }
        return best.sorted { $0.value.place != $1.value.place ? $0.value.place < $1.value.place : isLater($0.key, than: $1.key) }
    }

    /// The readings of entries, for an agent's search, which orders them itself: read a part at
    /// a time, as a common entry can be in most readings.
    private func usesInParts(
        of entryIDs: [Int64], partSize: Int = permittedPartSize, pause: @Sendable () async throws -> Void = pauseBetweenParts
    ) async throws -> [(entry: Int, reading: Int64, isBehind: Int64)] {
        var uses: [(entry: Int, reading: Int64, isBehind: Int64)] = []
        var inPart = 0
        for (place, entryID) in entryIDs.enumerated() {
            for table in EntryUseIndex.parts {
                var last: (isBehind: Int64, reading: Int64) = (-1, .max)
                while true {
                    var read = 0
                    _ = try database.query(
                        """
                        SELECT readingID, isBehind FROM \(table) WHERE entryID = ?1 AND (isBehind > ?2 OR (isBehind = ?2 AND readingID < ?3))
                        ORDER BY isBehind, readingID DESC LIMIT \(partSize)
                        """, [entryID, last.isBehind, last.reading]
                    ) { row in
                        read += 1
                        last = (row.integer(1), row.integer(0))
                        uses.append((place, row.integer(0), row.integer(1)))
                    }
                    inPart += max(read, 1)
                    if inPart >= partSize {
                        try await pause()
                        inPart = 0
                    }
                    if read < partSize { break }
                }
            }
        }
        _ = try database.query(
            "SELECT hit.key, entry.descriptionID FROM json_each(?1) AS hit JOIN entry ON entry.id = hit.value WHERE entry.passageID IS NULL",
            [Self.jsonArray(entryIDs)]
        ) { uses.append((Int($0.integer(0)), $0.integer(1), 0)) }
        return uses
    }

    /// The passage of each entry that has one, by entry.
    private func passages(ofEntries entryIDs: [Int64]) throws -> [Int64: Int64] {
        Dictionary(uniqueKeysWithValues: try database.query(
            "SELECT entry.id, entry.passageID FROM json_each(?) AS asked JOIN entry ON entry.id = asked.value WHERE entry.passageID IS NOT NULL",
            [Self.jsonArray(entryIDs)]
        ) { ($0.integer(0), $0.integer(1)) })
    }

    /// What a search with apps, sites or stretches of time is kept to: the readings, entries
    /// and, when asked for, pictures that fall inside them. `nil` when the query has none of
    /// them, so that nothing is worked out for a search of the whole library.
    ///
    /// The readings are those of the frames of the windows asked for in the stretches, and those
    /// that spans held in them: with windows asked for, those windows' descriptions and text,
    /// found through the indexes of spans by app; with none, any span's. The entries are those
    /// the readings show (the entry of each passage they hold, and the entry that a
    /// description is by itself), and the pictures those the frames show, each read the
    /// cheaper way (`values(of:in:whereKeyIsIn:)`). One stretch alone that holds every frame and
    /// the start of every span leaves nothing out, and is no scope.
    ///
    /// An agent has scopes of its own, of the permitted rows (`permittedScope(in:periods:withPictures:)`).
    /// - Parameter periods: The stretches of time, in order and apart; `nil` for all time.
    /// The entries by which an agent's words are weighed: the permitted text as a whole, also
    /// in a search kept to apps, sites or a period, as the user's words are weighed by the
    /// whole index. How often hidden text holds a word then changes no score. `nil` for the user.
    private func weightsOfWords(in scope: SearchScope?, query: SearchQuery, periods: [DateInterval]?, withPictures: Bool) async throws -> IdentifierSet? {
        guard Self.hiddenApps != nil else { return nil }
        if query.windows.isEmpty, periods == nil { return scope?.entries }
        return try await scopeOfPermittedText(withPictures: withPictures)?.entries
    }

    func scope(of query: SearchQuery, periods: [DateInterval]?, withPictures: Bool) async throws -> SearchScope? {
        let windows = query.windows
        if Self.hiddenApps != nil {
            if !windows.isEmpty || periods != nil { return try await permittedScope(in: windows, periods: periods, withPictures: withPictures) }
            // Text that only an excluded app showed would take places in the agent's orders. The
            // same scope is made when no app is excluded, so that the orders and the time the
            // first search takes do not tell that apart.
            return try await scopeOfPermittedText(withPictures: withPictures)
        }
        guard !windows.isEmpty || periods != nil else {
            periodFilter = nil
            return nil
        }
        let period = periods?.count == 1 ? periods?.first : nil
        // A filter bitset cache with room for one filter. Typing another word
        // changes the ranking, but the same rows still take part in it. A span
        // with no end yet can enter a future period as the clock advances.
        let now = Date()
        let started = period.map { $0.start.timeIntervalSince1970 < now.timeIntervalSince1970 } ?? false
        if started, let filter = periodFilter, filter.period == period,
           filter.scope.windows.hasSameBindings(as: windows) {
            if (filter.scope.pictures != nil) == withPictures {
                // It would not be kept if a frame inside had got other pictures.
                periodFilter?.scope.pictureChangeCount = framesGivenPictures.count
                return periodFilter?.scope ?? filter.scope
            }
            let scope = SearchScope(
                windows: windows, periods: periods, readings: filter.scope.readings, entries: filter.scope.entries,
                pictures: withPictures ? try values(of: "pictureID", in: "framePicture", whereKeyIsIn: filter.frames, key: "frameID") : nil,
                pictureChangeCount: framesGivenPictures.count, lastShown: nil
            )
            if withPictures { periodFilter?.scope = scope }
            return scope
        }
        periodFilter = nil
        if windows.isEmpty, let period {
            let reach = try database.query(
                """
                SELECT MIN((SELECT MIN(date) FROM frame), (SELECT MIN(startDate) FROM span)),
                    MAX((SELECT MAX(date) FROM frame), (SELECT MAX(startDate) FROM span))
                """
            ) { row in row.isNull(0) || row.isNull(1) ? nil : (first: row.date(0), last: row.date(1)) }
            if let reach = reach.first ?? nil, period.start <= reach.first, period.end >= reach.last {
                return nil
            }
        }
        // ?1 is the stretches (`SearchStretches`), ?2 the present (the end of a span still open),
        // ?3 the end of the last stretch, which an index can stop at, the windows' values after.
        let end = periods?.last?.end ?? .distantFuture
        let window = windows.sql(span: "window", firstParameter: 4)
        let held = windows.sql(span: "held", firstParameter: 4)
        let bindings: [(any SQLiteBindable)?] = [SearchStretches.packed(periods), now, end] + window.bindings
        var frames = IdentifierSet()
        var readings = IdentifierSet()
        _ = try database.query(
            windows.isEmpty
                ? "SELECT frame.id, frame.readingID FROM json_each(?1) AS during JOIN frame ON \(Self.isInside("frame.date", "during"))"
                : """
                SELECT frame.id, frame.readingID FROM span AS window CROSS JOIN frame ON frame.windowSpanID = window.id
                WHERE window.kind = 'window' AND \(window.sql) AND window.startDate <= ?3
                    AND \(SearchStretches.meets("window.startDate", "COALESCE(window.endDate, ?2)", in: "?1"))
                    AND \(SearchStretches.holds("frame.date", in: "?1", with: ("window.startDate", "COALESCE(window.endDate, ?2)")))
                """,
            // The frames of any window need only the stretches.
            windows.isEmpty ? [Self.jsonPeriods(periods)] : bindings
        ) { row in
            frames.insert(row.integer(0))
            if let reading = row.optionalInteger(1) { readings.insert(reading) }
        }
        if periods?.isEmpty == true {
            // No stretch: nothing is inside.
        } else if windows.isEmpty {
            // The spans that hold a reading, by the index of their readings, which holds
            // their dates too: a third of the spans, read without their rows.
            _ = try database.query(
                """
                SELECT json_extract(span.value, '$.reading') FROM span INDEXED BY span_reading
                WHERE json_extract(span.value, '$.reading') IS NOT NULL AND span.startDate <= ?3
                    AND \(SearchStretches.meets("span.startDate", "COALESCE(span.endDate, ?2)", in: "?1"))
                """,
                bindings
            ) { readings.insert($0.integer(0)) }
        } else {
            // What an app played is the app's as its windows are (`SpeechValue.bundleID`).
            var kinds = [SpanRecord.windowKind, WindowContentSource.kind]
            if windows.includesSound { kinds.append(SpanRecord.speechKind) }
            if windows.includesSound { kinds.append(SpanRecord.nowPlayingKind) }
            // Read by the index of plays, a device at a time: the index of apps has the process that
            // played, not the app it played for.
            let play = windows.sql(span: "held", firstParameter: 4, bundleID: WindowCondition.applicationBundleID)
            _ = try database.query(
                kinds.map { kind in
                    """
                    SELECT json_extract(held.value, '$.reading') FROM span AS held
                    WHERE held.kind = '\(kind)' AND \(kind == SpanRecord.nowPlayingKind ? "held.deviceID IN (SELECT id FROM device) AND \(play.sql)" : held.sql) AND held.startDate <= ?3
                        AND \(SearchStretches.meets("held.startDate", "COALESCE(held.endDate, ?2)", in: "?1")) AND json_extract(held.value, '$.reading') IS NOT NULL
                    """
                }.joined(separator: " UNION ALL "),
                bindings
            ) { readings.insert($0.integer(0)) }
        }
        let entries = try self.entries(shownBy: readings)
        let scope = SearchScope(
            windows: windows, periods: periods, readings: readings, entries: entries,
            pictures: withPictures ? try values(of: "pictureID", in: "framePicture", whereKeyIsIn: frames, key: "frameID") : nil,
            pictureChangeCount: framesGivenPictures.count, lastShown: nil
        )
        if started, let period { periodFilter = (period, frames, scope) }
        return scope
    }

    /// What some permitted rows show, as it is gathered for an agent's search.
    private struct ShownText {
        var readings = IdentifierSet()
        var entries = IdentifierSet()
        var pictures = IdentifierSet()
        var lastShown = (readings: Recency(), entries: Recency())

        /// Takes in a reading that the row `row` showed.
        mutating func add(reading: Int64, at time: Double, in place: Recency.Place, row: Int64) {
            readings.insert(reading)
            lastShown.readings.raise(reading, to: Recency.key(at: time, in: place, row: row))
        }

        /// Takes in a use of an entry, when its reading is among these.
        mutating func add(entry: Int64, ofReading reading: Int64, position: Int64) {
            guard readings.contains(reading) else { return }
            entries.insert(entry)
            lastShown.entries.raise(entry, to: Recency.key(lastShown.readings[reading], atPosition: position))
        }

        /// Takes out a reading that is shown nowhere. Its time goes too: it can be shown again,
        /// at an earlier time, and a time that is added only rises.
        mutating func remove(reading: Int64) {
            readings.remove(reading)
            lastShown.readings.set(reading, to: Recency.Key())
        }

        /// Takes out an entry that no reading among these shows, with its time.
        mutating func remove(entry: Int64) {
            entries.remove(entry)
            lastShown.entries.set(entry, to: Recency.Key())
        }

        func scope(in windows: WindowCondition = WindowCondition(), periods: [DateInterval]? = nil, withPictures: Bool) -> SearchScope {
            SearchScope(
                windows: windows, periods: periods, readings: readings, entries: entries, pictures: withPictures ? pictures : nil, lastShown: lastShown
            )
        }
    }

    /// What the permitted rows of the whole library show, for an agent's search while apps
    /// are excluded. Working it out reads every row. So it is done in parts, each a
    /// stretch of a table by its key, and kept for the next search. What changes meanwhile
    /// and afterwards is noted (`PermittedRows.ChangedText`) and corrected alone, also when a
    /// text was last shown.
    private struct PermittedText {
        enum Table { case frame, span, readingPassage }

        let permission: PermittedRows.Permission
        /// Whether the pictures of the frames are read too: only when pictures can be searched.
        let withPictures: Bool
        /// The tables not yet read to their end, and the last key read of the first of them.
        var tables: [Table] = [.frame, .span, .readingPassage]
        var last = Int64.min
        var text = ShownText()
    }

    /// What an agent is permitted did not stay the same long enough to be worked out while
    /// the library was held for a part. Whoever asked may ask again; the error tells nothing
    /// of what changed.
    struct PermittedTextChanged: Error {}

    /// How many rows of a table are read for an agent while the library is held, hidden or
    /// not: a few tens of milliseconds at most.
    static let permittedPartSize = 8_000

    /// Lets the library go between two parts of a long reading. A sleep does, for every other
    /// task that waits for the library. `Task.yield()` would let only those go first that
    /// are no less urgent.
    static let pauseBetweenParts: @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(1)) }

    /// Gathers the times of the excluded apps, by which an agent's rows are judged, a part at a
    /// time, before its statements need them. A statement that finds them not gathered, after
    /// a change of those times, reads what is left at once. A change between two parts makes
    /// the gathering begin again, which ends with an error when the times change each time.
    func gatherPermittedTimes(partSize: Int = permittedPartSize, pause: @Sendable () async throws -> Void = pauseBetweenParts) async throws {
        var beginnings = 0
        while true {
            let begun = permittedRows.gatheringsBegun
            let isGathered = try permittedRows.gatherPart(size: partSize)
            if permittedRows.gatheringsBegun != begun {
                beginnings += 1
                guard beginnings <= 5 else { throw PermittedTextChanged() }
            }
            if isGathered { return }
            try await pause()
        }
    }

    func scopeOfPermittedText(
        withPictures: Bool, partSize: Int = permittedPartSize, pause: @Sendable () async throws -> Void = pauseBetweenParts
    ) async throws -> SearchScope? {
        var beginnings = 0
        while true {
            try await gatherPermittedTimes(partSize: partSize, pause: pause)
            guard let permission = try permittedRows.permission() else { return nil }
            if permittedText?.permission !== permission || permittedRows.changedText == nil || withPictures && permittedText?.withPictures == false {
                beginnings += 1
                guard beginnings <= 5 else { throw PermittedTextChanged() }
                permittedText = PermittedText(permission: permission, withPictures: withPictures)
                permittedRows.beginNotingText()
                // Beginning again is a part of its own.
            } else if let text = try readPartOfPermittedText(size: partSize) {
                return text.scope(withPictures: withPictures)
            }
            try await pause()
        }
    }

    /// Reads the next part, or corrects some of what changed, where each row costs several
    /// look-ups. Returns the text once nothing is left to do. Several searches can take turns
    /// at it.
    private func readPartOfPermittedText(size: Int) throws -> ShownText? {
        guard var work = permittedText else { return nil }
        // A part that fails leaves nothing to go on from.
        permittedText = nil
        if let table = work.tables.first {
            let (name, key) = switch table {
            case .frame: ("frame", "id")
            case .span: ("span", "id")
            case .readingPassage: ("readingPassage", "readingID")
            }
            // All the passages of a reading are in one part.
            let end = try endOfPart("SELECT \(key) FROM \(name) WHERE \(key) > ?1 ORDER BY \(key)", [work.last], size: size) { $0.integer(0) }
            let part = [work.last, end ?? .max]
            switch table {
            case .frame:
                var frames = IdentifierSet()
                _ = try database.query("SELECT id, date, readingID FROM frame WHERE id > ?1 AND id <= ?2", part) { row in
                    frames.insert(row.integer(0))
                    if let reading = row.optionalInteger(2) { work.text.add(reading: reading, at: row.double(1), in: .picture, row: row.integer(0)) }
                }
                if work.withPictures {
                    _ = try database.query("SELECT frameID, pictureID FROM framePicture WHERE frameID > ?1 AND frameID <= ?2", part) { row in
                        if frames.contains(row.integer(0)) { work.text.pictures.insert(row.integer(1)) }
                    }
                }
            case .span:
                _ = try database.query("SELECT json_extract(value, '$.reading'), startDate, kind, id FROM span WHERE id > ?1 AND id <= ?2", part) { row in
                    if let reading = row.optionalInteger(0) {
                        work.text.add(reading: reading, at: row.double(1), in: .init(ofSpan: row.text(2)), row: row.integer(3))
                    }
                }
            case .readingPassage:
                _ = try database.query(
                    """
                    SELECT readingID, entryID, position FROM readingPassage WHERE readingID > ?1 AND readingID <= ?2 AND entryID IS NOT NULL
                    UNION ALL
                    SELECT descriptionID, id, 0 FROM entry WHERE descriptionID > ?1 AND descriptionID <= ?2 AND passageID IS NULL
                    """, part
                ) { work.text.add(entry: $0.integer(1), ofReading: $0.integer(0), position: $0.integer(2)) }
            }
            work.last = end ?? .min
            if end == nil { work.tables.removeFirst() }
        } else {
            try correct(&work.text, by: permittedRows.takeChangedText(atMost: max(1, size / 8)))
        }
        permittedText = work
        return work.tables.isEmpty && permittedRows.changedText?.count == 0 ? work.text : nil
    }

    /// The last key of a part of `size` rows; `nil` when fewer are left. It counts rows that
    /// are hidden too, so that a long hidden time is not read in one, and nothing but the key
    /// comes of them.
    /// - Parameter keys: The SQL for the keys, in order.
    private func endOfPart<Key>(_ keys: String, _ bindings: [(any SQLiteBindable)?], size: Int, map: (SQLiteRow) -> Key) throws -> Key? {
        try Self.$hiddenApps.withValue(nil) { try database.query("\(keys) LIMIT 1 OFFSET \(size - 1)", bindings, map: map).first }
    }

    private func correct(_ text: inout ShownText, by changed: PermittedRows.ChangedText) throws {
        func identifiers(_ asked: Set<Int64>, where condition: String) throws -> Set<Int64> {
            guard !asked.isEmpty else { return [] }
            return Set(try database.query(
                "SELECT asked.value FROM json_each(?1) AS asked WHERE \(condition)", [Self.jsonArray(Array(asked))]
            ) { $0.integer(0) })
        }
        // What is shown nowhere any more.
        let shown = try identifiers(changed.readings, where: """
            EXISTS (SELECT 1 FROM frame WHERE frame.readingID = asked.value)
                OR EXISTS (SELECT 1 FROM span INDEXED BY span_reading WHERE json_extract(span.value, '$.reading') = asked.value)
            """)
        let gone = changed.readings.subtracting(shown).filter(text.readings.contains)
        for reading in gone { text.remove(reading: reading) }
        let shownPictures = try identifiers(changed.pictures, where: """
            EXISTS (SELECT 1 FROM framePicture JOIN frame ON frame.id = framePicture.frameID WHERE framePicture.pictureID = asked.value)
            """)
        for picture in changed.pictures.subtracting(shownPictures) { text.pictures.remove(picture) }
        // What is shown now.
        var added: [Int64] = []
        _ = try database.query(
            "SELECT frame.readingID, frame.date, frame.id FROM json_each(?1) AS asked JOIN frame ON frame.id = asked.value WHERE frame.readingID IS NOT NULL",
            [Self.jsonArray(Array(changed.frames))]
        ) { row in
            added.append(row.integer(0))
            text.add(reading: row.integer(0), at: row.double(1), in: .picture, row: row.integer(2))
        }
        _ = try database.query(
            "SELECT json_extract(span.value, '$.reading'), span.startDate, span.kind, span.id FROM json_each(?1) AS asked JOIN span ON span.id = asked.value",
            [Self.jsonArray(Array(changed.spans))]
        ) { row in
            guard let reading = row.optionalInteger(0) else { return }
            added.append(reading)
            text.add(reading: reading, at: row.double(1), in: .init(ofSpan: row.text(2)), row: row.integer(3))
        }
        for use in try uses(ofReadings: added) { text.add(entry: use.entry, ofReading: use.reading, position: use.position) }
        for picture in try pictures(ofFrames: Array(changed.frames)) { text.pictures.insert(picture) }
        // An entry that lost a reading stays while another reading shows it.
        let doubted = try changed.entries.union(uses(ofReadings: Array(gone)).map(\.entry))
        readingScope.readings = text.readings
        defer { readingScope.readings = IdentifierSet() }
        let uses = EntryUseIndex.parts.map { "EXISTS (SELECT 1 FROM \($0) AS use WHERE use.entryID = asked.value AND readingIsInScope(use.readingID))" }
        let kept = try identifiers(doubted, where: """
            \(uses.joined(separator: " OR "))
                OR EXISTS (SELECT 1 FROM entry WHERE entry.id = asked.value AND entry.passageID IS NULL AND readingIsInScope(entry.descriptionID))
            """)
        for entry in doubted { if kept.contains(entry) { text.entries.insert(entry) } else { text.remove(entry: entry) } }
        try correctRecency(of: &text, losing: changed.readings, doubted: doubted)
    }

    /// Works out again when readings that lost a place were last shown, and the entries that
    /// they and the doubted entries show: a key can go down, as the place that showed a text
    /// last can go. Keys only rise as places are added.
    private func correctRecency(of text: inout ShownText, losing readings: Set<Int64>, doubted: Set<Int64>) throws {
        let readings = readings.filter(text.readings.contains)
        var keys: [Int64: Recency.Key] = [:]
        if !readings.isEmpty {
            let asked = [Self.jsonArray(Array(readings))]
            _ = try database.query(
                "SELECT frame.readingID, frame.date, frame.id FROM json_each(?1) AS asked JOIN frame ON frame.readingID = asked.value", asked
            ) { row in
                let key = Recency.key(at: row.double(1), in: .picture, row: row.integer(2))
                keys[row.integer(0)] = max(keys[row.integer(0)] ?? Recency.Key(), key)
            }
            _ = try database.query(
                """
                SELECT asked.value, span.startDate, span.kind, span.id FROM json_each(?1) AS asked
                CROSS JOIN span INDEXED BY span_reading ON json_extract(span.value, '$.reading') = asked.value
                """, asked
            ) { row in
                let key = Recency.key(at: row.double(1), in: .init(ofSpan: row.text(2)), row: row.integer(3))
                keys[row.integer(0)] = max(keys[row.integer(0)] ?? Recency.Key(), key)
            }
            for reading in readings { text.lastShown.readings.set(reading, to: keys[reading] ?? Recency.Key()) }
        }
        let entries = try doubted.union(uses(ofReadings: Array(readings)).map(\.entry)).filter(text.entries.contains)
        guard !entries.isEmpty else { return }
        var entryKeys: [Int64: Recency.Key] = [:]
        _ = try database.query(
            """
            \(EntryUseIndex.eachPart { "SELECT use.entryID, use.readingID, use.position FROM json_each(?1) AS asked JOIN \($0) AS use ON use.entryID = asked.value" })
            UNION ALL
            SELECT entry.id, entry.descriptionID, 0 FROM json_each(?1) AS asked JOIN entry ON entry.id = asked.value WHERE entry.passageID IS NULL
            """, [Self.jsonArray(Array(entries))]
        ) { row in
            let (entry, reading) = (row.integer(0), row.integer(1))
            guard text.readings.contains(reading) else { return }
            entryKeys[entry] = max(entryKeys[entry] ?? Recency.Key(), Recency.key(text.lastShown.readings[reading], atPosition: row.integer(2)))
        }
        for entry in entries { text.lastShown.entries.set(entry, to: entryKeys[entry] ?? Recency.Key()) }
    }

    /// The entries that some readings show, each with its place in the text of the reading.
    private func uses(ofReadings readings: [Int64]) throws -> [(reading: Int64, entry: Int64, position: Int64)] {
        guard !readings.isEmpty else { return [] }
        return try database.query(
            """
            SELECT use.readingID, use.entryID, use.position FROM json_each(?1) AS asked JOIN readingPassage AS use ON use.readingID = asked.value
            WHERE use.entryID IS NOT NULL
            UNION ALL
            SELECT entry.descriptionID, entry.id, 0 FROM json_each(?1) AS asked JOIN entry ON entry.descriptionID = asked.value WHERE entry.passageID IS NULL
            """, [Self.jsonArray(readings)]
        ) { ($0.integer(0), $0.integer(1), $0.integer(2)) }
    }

    /// The pictures that some frames show. Of a frame that is hidden, none.
    private func pictures(ofFrames frames: [Int64]) throws -> [Int64] {
        guard !frames.isEmpty else { return [] }
        return try database.query(
            """
            SELECT framePicture.pictureID FROM json_each(?1) AS asked JOIN frame ON frame.id = asked.value
            JOIN framePicture ON framePicture.frameID = frame.id
            """, [Self.jsonArray(frames)]
        ) { $0.integer(0) }
    }

    /// The scope of an agent's search with apps, sites or stretches of time: what the same
    /// rows give the user (`scope(of:periods:withPictures:)`), read in parts. It is not kept,
    /// since an agent does not search letter by letter. What is recorded between two parts
    /// can be missing. What changes so that it may not be given has the answer refused
    /// (`AnswerRevision`).
    func permittedScope(
        in windows: WindowCondition, periods: [DateInterval]?, withPictures: Bool, partSize: Int = permittedPartSize,
        pause: @Sendable () async throws -> Void = pauseBetweenParts
    ) async throws -> SearchScope {
        var text = ShownText()
        var frames: [Int64] = []
        let now = Date().timeIntervalSince1970
        if windows.isEmpty {
            // The stretches with a person can be thousands, each with little in it.
            var began = ContinuousClock.now
            for period in periods ?? [] {
                let (start, end) = (period.start.timeIntervalSince1970, period.end.timeIntervalSince1970)
                var last = start.nextDown
                while true {
                    let next = try endOfPart("SELECT date FROM frame WHERE date > ?1 AND date <= ?2 ORDER BY date", [last, end], size: partSize) { $0.double(0) }
                    _ = try database.query("SELECT id, date, readingID FROM frame WHERE date > ?1 AND date <= ?2", [last, next ?? end]) { row in
                        if withPictures { frames.append(row.integer(0)) }
                        if let reading = row.optionalInteger(2) { text.add(reading: reading, at: row.double(1), in: .picture, row: row.integer(0)) }
                    }
                    if began.duration(to: .now) > .milliseconds(10) {
                        try await pause()
                        began = .now
                    }
                    guard let next else { break }
                    last = next
                }
                func add(_ row: SQLiteRow) {
                    guard let reading = row.optionalInteger(0) else { return }
                    text.add(reading: reading, at: row.double(1), in: .init(ofSpan: row.text(2)), row: row.integer(3))
                }
                // What held as the period began, and what began in it.
                _ = try database.query(
                    """
                    SELECT json_extract(span.value, '$.reading'), span.startDate, span.kind, span.id FROM spanTime CROSS JOIN span ON span.id = spanTime.id
                    WHERE spanTime.startDate <= ?1 AND spanTime.endDate >= ?1 AND span.startDate <= ?1 AND COALESCE(span.endDate, ?2) > ?1
                    """, [start, now], map: add
                )
                last = start
                while true {
                    let next = try endOfPart("SELECT startDate FROM span WHERE startDate > ?1 AND startDate <= ?2 ORDER BY startDate", [last, end], size: partSize) { $0.double(0) }
                    _ = try database.query(
                        """
                        SELECT json_extract(value, '$.reading'), startDate, kind, id FROM span WHERE startDate > ?1 AND startDate <= ?2
                            AND COALESCE(endDate, ?3) > ?4
                        """, [last, next ?? end, now, start], map: add
                    )
                    if began.duration(to: .now) > .milliseconds(10) {
                        try await pause()
                        began = .now
                    }
                    guard let next else { break }
                    last = next
                }
            }
        } else {
            // The indexes of spans by app and of frames by window lead to them, a part at a time.
            let stretches = SearchStretches.packed(periods), end = periods?.last?.end ?? .distantFuture
            var kinds = [SpanRecord.windowKind, WindowContentSource.kind]
            // What an app played is the app's as its windows are (`SpeechValue.bundleID`).
            if windows.includesSound { kinds.append(SpanRecord.speechKind) }
            let held = windows.sql(span: "held", firstParameter: 6)
            let wanted = "\(SearchStretches.meets("held.startDate", "COALESCE(held.endDate, ?2)", in: "?1")) AND \(held.sql)"
            // Read by the index of plays: the index of apps has the process that played, not the app it played for.
            let play = windows.sql(span: "held", firstParameter: 6, bundleID: WindowCondition.applicationBundleID)
            let wantedPlay = "\(SearchStretches.meets("held.startDate", "COALESCE(held.endDate, ?2)", in: "?1")) AND \(play.sql)"
            var windowIDs: [Int64] = []
            func add(kind: String) -> (SQLiteRow) -> Void {
                { row in
                    if kind == SpanRecord.windowKind { windowIDs.append(row.integer(0)) }
                    if let reading = row.optionalInteger(1) { text.add(reading: reading, at: row.double(2), in: .init(ofSpan: kind), row: row.integer(0)) }
                }
            }
            if windows.bundleIDs.isEmpty {
                // Sites alone: the spans are read by their key, hidden or not.
                var last = Int64.min
                while true {
                    // Each span is judged by its app and time once for each kind asked: a part is a
                    // fourth as long, to be read in as little time as one of the whole library. The
                    // kind is kept out of the choice of an index, so that the part is read by its key.
                    let next = try endOfPart("SELECT id FROM span WHERE id > ?1 ORDER BY id", [last], size: partSize / 4) { $0.integer(0) }
                    for kind in kinds {
                        _ = try database.query(
                            """
                            SELECT held.id, json_extract(held.value, '$.reading'), held.startDate FROM span AS held
                            WHERE held.id > ?4 AND held.id <= ?5 AND +held.kind = '\(kind)' AND held.startDate <= ?3 AND \(wanted)
                            """, [stretches, now, end, last, next ?? .max] + held.bindings, map: add(kind: kind)
                        )
                    }
                    try await pause()
                    guard let next else { break }
                    last = next
                }
            } else {
                // Of each app, each kind in the order of its index, from where the last part ended.
                let appParameter = "?\(6 + held.bindings.count)", frontParameter = "?\(7 + held.bindings.count)"
                for bundleID in windows.bundleIDs.sorted() {
                    for kind in kinds {
                        // The index of windows has whether a window is in front before the time.
                        let fronts: [Int64?] = kind == SpanRecord.windowKind ? [1, 0, nil] : [nil]
                        for front in fronts {
                            let isFront = kind == SpanRecord.windowKind ? "AND json_extract(held.value, '$.isFront') IS \(frontParameter)" : "AND \(frontParameter) IS NULL"
                            var last: (date: Double, id: Int64) = (-.infinity, .min)
                            while true {
                                var count = 0
                                let add = add(kind: kind)
                                // What is not wanted is counted too, so that a part is never longer.
                                _ = try database.query(
                                    """
                                    SELECT held.id, json_extract(held.value, '$.reading'), held.startDate, \(wanted) FROM span AS held
                                    WHERE held.kind = '\(kind)' AND json_extract(held.value, '$.bundleID') = \(appParameter) \(isFront)
                                        AND (held.startDate, held.id) > (?4, ?5) AND held.startDate <= ?3
                                    ORDER BY held.startDate, held.id LIMIT \(partSize)
                                    """, [stretches, now, end, last.date, last.id] + held.bindings + [bundleID, front]
                                ) { row in
                                    count += 1
                                    last = (row.double(2), row.integer(0))
                                    if row.integer(3) != 0 { add(row) }
                                }
                                try await pause()
                                if count < partSize { break }
                            }
                        }
                    }
                }
            }
            for device in windows.includesSound ? try database.query("SELECT id FROM device ORDER BY id", map: { $0.integer(0) }) : [] {
                var last: (date: Double, id: Int64) = (-.infinity, .min)
                while true {
                    var count = 0
                    let add = add(kind: SpanRecord.nowPlayingKind)
                    _ = try database.query(
                        """
                        SELECT held.id, json_extract(held.value, '$.reading'), held.startDate, \(wantedPlay) FROM span AS held
                        WHERE held.kind = 'nowPlaying' AND held.deviceID = ?\(6 + play.bindings.count) AND (held.startDate, held.id) > (?4, ?5) AND held.startDate <= ?3
                        ORDER BY held.startDate, held.id LIMIT \(partSize)
                        """, [stretches, now, end, last.date, last.id] + play.bindings + [device]
                    ) { row in
                        count += 1
                        last = (row.double(2), row.integer(0))
                        if row.integer(3) != 0 { add(row) }
                    }
                    try await pause()
                    if count < partSize { break }
                }
            }
            // The frames of each window by their key, a part at a time however long a window is.
            // A window counts as one frame at least, so that many short ones make a part too.
            var inPart = 0
            for window in windowIDs {
                var last = Int64.min
                while true {
                    let next = try endOfPart(
                        "SELECT id FROM frame WHERE windowSpanID = ?1 AND id > ?2 ORDER BY id", [window, last], size: partSize
                    ) { $0.integer(0) }
                    _ = try database.query(
                        """
                        SELECT frame.id, frame.date, frame.readingID FROM span AS held CROSS JOIN frame ON frame.windowSpanID = held.id
                        WHERE held.id = ?3 AND frame.id > ?4 AND frame.id <= ?5
                            AND \(SearchStretches.holds("frame.date", in: "?1", with: ("held.startDate", "COALESCE(held.endDate, ?2)")))
                        """, [stretches, now, window, last, next ?? .max]
                    ) { row in
                        inPart += 1
                        if withPictures { frames.append(row.integer(0)) }
                        if let reading = row.optionalInteger(2) { text.add(reading: reading, at: row.double(1), in: .picture, row: row.integer(0)) }
                    }
                    inPart = next == nil ? inPart + 1 : partSize
                    if inPart >= partSize {
                        try await pause()
                        inPart = 0
                    }
                    guard let next else { break }
                    last = next
                }
            }
            try await pause()
        }
        for part in Self.parts(of: text.readings.identifiers, size: partSize / 8) {
            for use in try uses(ofReadings: Array(part)) { text.add(entry: use.entry, ofReading: use.reading, position: use.position) }
            try await pause()
        }
        for part in Self.parts(of: frames, size: partSize / 4) {
            for picture in try pictures(ofFrames: Array(part)) { text.pictures.insert(picture) }
            try await pause()
        }
        return text.scope(in: windows, periods: periods, withPictures: withPictures)
    }

    private static func parts(of identifiers: [Int64], size: Int) -> [ArraySlice<Int64>] {
        let size = max(1, size)
        return stride(from: 0, to: identifiers.count, by: size).map { identifiers[$0..<min($0 + size, identifiers.count)] }
    }

    /// The entries that the readings show: the entry of each passage they hold, and the entry
    /// that a description is by itself. They are worked out from the smaller side, as a
    /// database plans a semi-join or an anti-join (`NOT EXISTS`): from the readings given, or,
    /// when they are most of the library, as every entry but those that only other readings
    /// show. Such an entry is among the entries of the other readings, and has no use by a
    /// reading given: the uses by entry (`EntryUseIndex`) are read until one is.
    private func entries(shownBy readings: IdentifierSet) throws -> IdentifierSet {
        let readingCount = try database.query("SELECT COUNT(*) FROM reading") { Int($0.integer(0)) }.first ?? 0
        var entries: IdentifierSet
        if readingCount - readings.count >= readings.count {
            entries = try values(of: "entryID", in: "readingPassage", whereKeyIsIn: readings, key: "readingID")
        } else {
            let others = try database.query("SELECT id FROM reading") { $0.integer(0) }.filter { !readings.contains($0) }
            // Every entry that is stored, of passages: an identifier of an entry deleted may
            // still be in an index of entries that has not caught up.
            entries = IdentifierSet(try database.query("SELECT id FROM entry WHERE passageID IS NOT NULL") { $0.integer(0) })
            readingScope.readings = readings
            defer { readingScope.readings = IdentifierSet() }
            let isShown = { (table: String) in "EXISTS (SELECT 1 FROM \(table) AS use WHERE use.entryID = other.entryID AND readingIsInScope(use.readingID))" }
            _ = try database.query(
                """
                SELECT other.entryID FROM (
                    SELECT DISTINCT use.entryID FROM json_each(?1) AS asked JOIN readingPassage AS use ON use.readingID = asked.value WHERE use.entryID IS NOT NULL
                ) AS other
                WHERE NOT \(isShown("main.entryUse")) AND NOT \(isShown("temp.recentEntryUse"))
                """,
                [Self.jsonArray(others)]
            ) { entries.remove($0.integer(0)) }
        }
        // The descriptions by themselves are few beside the passages: one for each document.
        _ = try database.query("SELECT id, descriptionID FROM entry WHERE passageID IS NULL") { row in
            if readings.contains(row.integer(1)) { entries.insert(row.integer(0)) }
        }
        return entries
    }

    /// The values of a column, where it has one, in the rows of a table whose key is one of
    /// `keys`; the key leads the table's primary key. They are read the cheaper of two ways: by looking up
    /// each key, or by reading the whole table once and passing over the rows of other keys.
    /// A look-up costs about as much as reading the rows of `scanCostOfALookUp` keys, so the
    /// table is read whole when the keys asked for are more than that share of all keys.
    private func values(of column: String, in table: String, whereKeyIsIn keys: IdentifierSet, key: String) throws -> IdentifierSet {
        var values = IdentifierSet()
        let count = keys.count
        guard count > 0 else { return values }
        let highest = try database.query("SELECT MAX(\(key)) FROM \(table)") { $0.optionalInteger(0) }.first.flatMap { $0 } ?? 0
        if Double(count) * Self.scanCostOfALookUp >= Double(highest) {
            _ = try database.query("SELECT \(key), \(column) FROM \(table) WHERE \(column) IS NOT NULL") { row in
                if keys.contains(row.integer(0)) { values.insert(row.integer(1)) }
            }
        } else {
            _ = try database.query(
                "SELECT row.\(column) FROM json_each(?) AS asked JOIN \(table) AS row ON row.\(key) = asked.value WHERE row.\(column) IS NOT NULL",
                [Self.jsonArray(keys.identifiers)]
            ) { values.insert($0.integer(0)) }
        }
        return values
    }

    /// The frames that hold every word, each with the word to mark by an edit or zero.
    private func frames(_ frameIDs: [Int64], holdingEvery terms: [String], rule: WordIndexRule) async throws -> [Int64: Int] {
        guard !frameIDs.isEmpty else { return [:] }
        let uses = try database.query(
            """
            SELECT frame.id, use.entryID FROM json_each(?1) AS asked JOIN frame ON frame.id = asked.value
            JOIN reading ON reading.id = frame.readingID JOIN readingPassage AS use ON use.readingID = reading.id
            WHERE reading.source = ?2 AND use.entryID IS NOT NULL
            UNION ALL
            SELECT frame.id, entry.id FROM json_each(?1) AS asked JOIN frame ON frame.id = asked.value
            JOIN reading ON reading.id = frame.readingID JOIN entry ON entry.descriptionID = reading.descriptionID
            WHERE reading.source = ?2 AND entry.passageID IS NULL
            """,
            [Self.jsonArray(frameIDs), TextReading.Source.recognition.rawValue]
        ) { ($0.integer(0), $0.integer(1)) }
        // Ordinary words can be spread over the picture. Check them without starting
        // a fallback on each word separately, which could forgive several mistakes.
        let ordinary: WordIndexRule = rule == .oneEdit || rule == .any ? .every : rule
        var holding = Set(uses.map(\.0))
        for (word, term) in terms.enumerated() where !holding.isEmpty {
            let entries = try await wordIndex.entries(
                holding: term, asPrefix: word == terms.count - 1, among: Array(Set(uses.filter { holding.contains($0.0) }.map(\.1))),
                rule: ordinary, in: self
            )
            holding.formIntersection(uses.lazy.filter { entries[$0.1] != nil }.map(\.0))
        }
        var matches = Dictionary(uniqueKeysWithValues: holding.map { ($0, 0) })
        if rule == .oneEdit {
            // The edit and its supporting words must be in the same entry. Ask
            // about the whole query at once, including all the parts of a name.
            let remaining = uses.filter { !holding.contains($0.0) }
            let edits = try await wordIndex.entries(
                holding: terms.joined(separator: " "), asPrefix: true, among: Array(Set(remaining.map(\.1))), rule: .oneEdit, in: self
            )
            for (frame, entry) in remaining {
                if let edit = edits[entry] { matches[frame] = min(matches[frame] ?? edit, edit) }
            }
        }
        return matches
    }

    /// A moment found in a window's own text, which no picture holds, is shown at the picture
    /// of the same visit to the window that shows what was found. The text said what the page
    /// held, and the picture that shows it is the screen of the page that was being read. The
    /// pictures looked at are the latest of each reading of the visit inside the search's
    /// times, up to `orderLength` readings.
    ///
    /// The latest picture whose recognized text holds every word stands first. Where none
    /// does, a moment whose passage holds every word stays where it is. For any other, as one
    /// found by meaning, the passage that led to the moment is the query, and
    /// the pictures are ranked by the passage's words that the text of their front window
    /// holds, split and folded as the index does (`WordIndex.words`), each word weighed by its
    /// inverse document frequency over the pictures of the visit: a binary independence
    /// ranking (Robertson and Spärck Jones, 1976), which is BM25 with k1 = 0. The picture
    /// with the highest score is shown, the latest of those that tie, when it is higher than
    /// the score of the picture the moment already has; a visit none of whose pictures shows
    /// more of the passage keeps it. Only the first `placedByPassage` moments are placed so:
    /// the text of every picture of a visit is split into words, which is what this costs;
    /// the words of a reading are kept between searches (`ReadingWords`).
    private func screensShowing(
        _ terms: [String], rule: WordIndexRule, instead moments: [SearchMoment], periods: [DateInterval]?
    ) async throws -> [SearchMoment] {
        let held = moments.enumerated().compactMap { index, moment -> (Int, Int64)? in
            guard let frame = moment.frame, moment.source != .recognition, moment.source != .transcription, !moment.isFoundByPicture else { return nil }
            return (index, frame.id)
        }
        guard !terms.isEmpty, !held.isEmpty else { return moments }
        let showing = try await frames(held.map(\.1), holdingEvery: terms, rule: rule)
        let away = held.filter { showing[$0.1] == nil }
        guard !away.isEmpty else { return moments }
        // The latest picture of each reading of each visit, latest first, inside the search's
        // times; and the reading of the picture each moment has.
        let during = SearchStretches.packed(periods)
        let pictures = try database.query(
            """
            SELECT asked.value, seen.readingID, frame.id, frame.readingID
            FROM json_each(?1) AS asked JOIN frame AS seen ON seen.id = asked.value
            JOIN frame ON frame.id IN (
                SELECT MAX(shown.id) FROM \(Self.viewableFrames)
                WHERE shown.windowSpanID = seen.windowSpanID AND shown.readingID IS NOT NULL AND \(SearchStretches.holds("shown.date", in: "?2"))
                GROUP BY shown.readingID ORDER BY MAX(shown.id) DESC LIMIT \(Self.orderLength)
            )
            ORDER BY asked.value, frame.id DESC
            """,
            [Self.jsonArray(away.map(\.1)), during]
        ) { (seen: $0.integer(0), seenReading: $0.optionalInteger(1), frame: $0.integer(2), reading: $0.integer(3)) }
        let holding = try await frames(Array(Set(pictures.map(\.frame))), holdingEvery: terms, rule: rule)
        var byWords: [Int64: Int64] = [:]
        for picture in pictures where byWords[picture.seen] == nil && holding[picture.frame] != nil {
            byWords[picture.seen] = picture.frame
        }
        var better: [Int: Int64] = [:]
        for (index, frameID) in away {
            if let frame = byWords[frameID] { better[index] = frame }
        }
        // A passage that holds every word is a match by words, which stays where it is.
        let unplaced = away.filter { better[$0.0] == nil && moments[$0.0].passageID != nil }
        let complete = try await wordIndex.entries(
            holding: terms.joined(separator: " "), asPrefix: true, among: Array(Set(unplaced.compactMap { moments[$0.0].entryID })),
            rule: .every, in: self
        )
        let byPassage = unplaced.compactMap { index, frameID -> (index: Int, passageID: Int64, seen: Int64)? in
            guard index < Self.placedByPassage else { return nil }
            let moment = moments[index]
            guard let passageID = moment.passageID, moment.entryID.flatMap({ complete[$0] }) == nil else { return nil }
            return (index, passageID, frameID)
        }
        if !byPassage.isEmpty {
            let visits = Dictionary(grouping: pictures, by: \.seen)
            for (index, frame) in try picturesShowing(passages: byPassage.map { ($0.index, $0.passageID, visits[$0.seen] ?? []) }) {
                better[index] = frame
            }
        }
        guard !better.isEmpty else { return moments }
        let references = try database.query(
            "SELECT \(Self.frameColumns) FROM json_each(?1) AS asked JOIN frame ON frame.id = asked.value \(Self.frameJoins)",
            [Self.jsonArray(Array(Set(better.values)))]
        ) { Self.frameReference($0) }
        let byID = Dictionary(uniqueKeysWithValues: references.map { ($0.id, $0) })
        var result = moments
        for (index, frameID) in better {
            guard let frame = byID[frameID] else { continue }
            result[index] = result[index].shown(at: frame)
        }
        return result
    }

    /// For each moment, by its index, the picture of its visit that shows the most of the
    /// passage that led to it, where that is more than the picture it has shows
    /// (`screensShowing`). `pictures` are the visit's, latest first, each with the reading of
    /// the picture the moment has.
    private func picturesShowing(
        passages asked: [(index: Int, passageID: Int64, pictures: [(seen: Int64, seenReading: Int64?, frame: Int64, reading: Int64)])]
    ) throws -> [Int: Int64] {
        let readings = Set(asked.flatMap { $0.pictures.flatMap { [$0.reading] + ($0.seenReading.map { [$0] } ?? []) } })
        guard !readings.isEmpty else { return [:] }
        let hashes = try database.query(
            "SELECT reading.id, reading.hash FROM json_each(?1) AS asked JOIN reading ON reading.id = asked.value",
            [Self.jsonArray(Array(readings))]
        ) { (reading: $0.integer(0), hash: $0.data(1)) }
        var wordsOfReading: [Int64: [UInt64]] = [:]
        var unknown: [Int64: Data] = [:]
        for (reading, hash) in hashes {
            if let words = readingWords.words(ofReading: hash) { wordsOfReading[reading] = words } else { unknown[reading] = hash }
        }
        let shown = unknown.isEmpty ? [] : try database.query(
            """
            SELECT use.readingID, use.passageID FROM json_each(?1) AS asked
            JOIN readingPassage AS use ON use.readingID = asked.value
            WHERE use.part = ?2
            """,
            [Self.jsonArray(Array(unknown.keys)), TextReading.Part.frontWindow.rawValue]
        ) { (reading: $0.integer(0), passage: $0.integer(1)) }
        let texts = try passageTexts(Set(shown.map(\.passage) + asked.map(\.passageID)))
        // Each passage is split once: the readings of a visit share some of them.
        var wordsOfPassage: [Int64: [UInt64]] = [:]
        for passage in Set(shown.map(\.passage)) { wordsOfPassage[passage] = texts[passage].map(WordIndex.words(of:)) ?? [] }
        for (reading, uses) in Dictionary(grouping: shown, by: \.reading) {
            let words = Array(Set(uses.flatMap { wordsOfPassage[$0.passage] ?? [] })).sorted()
            wordsOfReading[reading] = words
            if let hash = unknown[reading] { readingWords.hold(words, ofReading: hash) }
        }
        for (reading, hash) in unknown where wordsOfReading[reading] == nil {
            wordsOfReading[reading] = []
            readingWords.hold([], ofReading: hash)
        }
        var found: [Int: Int64] = [:]
        for moment in asked {
            try Task.checkCancellation()
            // In a fixed order, so that each picture's score is summed the same way at every
            // launch, whose last bits decide between pictures whose scores tie.
            let query = (texts[moment.passageID].map(WordIndex.words(of:)) ?? []).sorted()
            guard !query.isEmpty else { continue }
            let visit = Array(Set(moment.pictures.map(\.reading) + moment.pictures.compactMap(\.seenReading)))
            // The passage's words each picture shows, by their place in `query`: both lists are
            // sorted, so one walk along the two finds them.
            var held: [Int64: [Int]] = [:]
            var counts = [Int](repeating: 0, count: query.count)
            for reading in visit {
                let words = wordsOfReading[reading] ?? []
                var places: [Int] = []
                var place = 0
                var other = 0
                while place < query.count, other < words.count {
                    if query[place] == words[other] {
                        places.append(place)
                        counts[place] += 1
                        place += 1
                        other += 1
                    } else if query[place] < words[other] {
                        place += 1
                    } else {
                        other += 1
                    }
                }
                held[reading] = places
            }
            // A word shown in fewer pictures of the visit tells more about which shows the
            // passage: inverse document frequency over the visit's pictures (Robertson and
            // Spärck Jones, 1976), in the form BM25 takes, which is never negative.
            let pictureCount = Double(visit.count)
            let weights = counts.map { count in log(1 + (pictureCount - Double(count) + 0.5) / (Double(count) + 0.5)) }
            func score(of reading: Int64) -> Double { (held[reading] ?? []).reduce(0) { $0 + weights[$1] } }
            var choice: (frame: Int64, score: Double)?
            for picture in moment.pictures {
                let value = score(of: picture.reading)
                if value > (choice?.score ?? 0) { choice = (picture.frame, value) }
            }
            let current = moment.pictures.first?.seenReading.map(score(of:)) ?? 0
            if let choice, choice.score > current { found[moment.index] = choice.frame }
        }
        return found
    }

    /// The text recognized in each of the frames whose text holds every word, by frame. A
    /// frame's text is the entries its reading shows, so a word of the description of the
    /// frame's window counts as held, in any part of the description.
    private func recognizedText(
        ofFrames frameIDs: [Int64], holdingEvery terms: [String], rule: WordIndexRule = .automatic
    ) async throws -> [Int64: (reading: TextReading, edit: Int)] {
        let holding = try await frames(frameIDs, holdingEvery: terms, rule: rule)
        guard !holding.isEmpty else { return [:] }
        // The frames' readings and the passages of each, then the layouts and the text of
        // all of them in one read of the blocks: frames near in time hold the same passages.
        let shown = try database.query(
            """
            SELECT frame.id, frame.readingID, use.part, use.passageID
            FROM json_each(?) AS asked JOIN frame ON frame.id = asked.value
            JOIN readingPassage AS use ON use.readingID = frame.readingID
            ORDER BY frame.id, use.position
            """,
            [Self.jsonArray(Array(holding.keys))]
        ) { (frame: $0.integer(0), reading: $0.integer(1), part: TextReading.Part(rawValue: $0.integer(2)) ?? .elsewhere, passage: $0.integer(3)) }
        let layouts = try blocks.values(of: .readingLayout, rows: Set(shown.map(\.reading))) { Data($0) }
        let texts = try passageTexts(Set(shown.map(\.passage)))
        var readings: [Int64: (layout: Data, passages: [TextReading.Passage])] = [:]
        for use in shown {
            guard let text = texts[use.passage] else { throw ValueBlocks.MissingValue(table: BlockedColumn.passageText.recent, row: use.passage) }
            readings[use.frame, default: (layouts[use.reading] ?? Data(), [])].passages.append(TextReading.Passage(part: use.part, text: text))
        }
        return Dictionary(uniqueKeysWithValues: readings.map { frame, value in
            (frame, (TextReading(source: .recognition, passages: value.passages, layout: value.layout), holding[frame] ?? 0))
        })
    }

    /// The text of some passages, by passage.
    private func passageTexts(_ passages: Set<Int64>) throws -> [Int64: String] {
        try blocks.values(of: .passageText, rows: passages) { String(decoding: $0, as: UTF8.self) }
    }

    /// A frame identifies a screen match. Each spoken sentence has a time and
    /// identity of its own, even when the picture stays still through a whole call.
    /// - Parameter prefersPictures: Whether a moment with a picture stands before a later one
    ///   without. When not, the latest is given.
    private func moments(
        of readingIDs: [Int64], windows: WindowCondition, periods: [DateInterval]? = nil, prefersPictures: Bool = true
    ) throws -> [Int64: SearchMoment] {
        try database.readSnapshot {
            let sources = try sources(ofReadings: readingIDs)
            let screen = readingIDs.filter { sources[$0] != .transcription }
            let pictures = try screenMoments(of: screen, sources: sources, windows: windows, periods: periods)
            var found: [Int64: SearchMoment] = [:]
            for (id, picture) in pictures {
                found[id] = SearchMoment(place: .frame(picture.frame), date: picture.date, source: sources[id])
            }
            for id in screen where sources[id] != .recognition && (found[id] == nil || !prefersPictures) {
                guard let moment = try momentWithNoPicture(
                    of: id, source: sources[id], windows: windows, periods: periods, prefersFront: prefersPictures
                ),
                      moment.date > found[id]?.date ?? .distantPast else { continue }
                found[id] = moment
            }
            guard windows.includesSound, sources.values.contains(.transcription) else { return found }
            // Identical words can be heard from different apps. Apply the scope to
            // the sentence that played, independently of the window on the screen.
            let source = windows.sql(span: "span", firstParameter: 6)
            let stretches = periods?.filter { $0.duration > 0 } ?? [DateInterval(start: .distantPast, end: .distantFuture)]
            for (id, kind) in sources where kind == .transcription {
                found[id] = try spokenMoment(of: id, periods: stretches, source: source, prefersPictures: prefersPictures)
            }
            return found
        }
    }

    /// The latest time a window had its title, held a text, or something played, with no picture,
    /// for a reading. `prefersFront` puts the times a window was in front before its later ones
    /// behind another. A time whose picture is in a movie still being written is passed over: the
    /// picture can be looked at once the movie is complete, and nothing stands in for it until then.
    private func momentWithNoPicture(
        of readingID: Int64, source: TextReading.Source?, windows: WindowCondition, periods: [DateInterval]?, prefersFront: Bool
    ) throws -> SearchMoment? {
        let held = windows.sql(span: "held", firstParameter: 6, bundleID: WindowCondition.applicationBundleID)
        let now = Date()
        let latest = try database.query(
            """
            SELECT held.id, held.startDate, held.endDate, COALESCE(json_extract(held.value, '$.parentBundleID'), json_extract(held.value, '$.bundleID')),
                held.kind = 'window' AND NOT COALESCE(json_extract(held.value, '$.isFront'), 0), held.kind = 'window'
            FROM span AS held INDEXED BY span_reading
            WHERE json_extract(held.value, '$.reading') = ?1 AND held.startDate <= ?2 AND held.kind != 'speech' AND \(held.sql)
                AND \(SearchStretches.meets("held.startDate", "COALESCE(held.endDate, ?4)", in: "?3"))
            ORDER BY held.startDate DESC, held.id DESC LIMIT ?5
            """, [readingID, periods?.last?.end ?? .distantFuture, SearchStretches.packed(periods), now, Self.timesWithNoPicture] + held.bindings
        ) { (id: $0.integer(0), start: $0.date(1), end: $0.isNull(2) ? now : $0.date(2), bundleID: $0.optionalText(3), isBehind: $0.bool(4), isWindow: $0.bool(5)) }
        for span in prefersFront ? latest.filter({ !$0.isBehind }) + latest.filter(\.isBehind) : latest {
            // A span ends just before its end date, so a period that begins then does not hold it.
            let period = periods?.last { $0.end >= span.start && ($0.start < span.end || $0.start == span.start) }
            let date = max(span.start, period?.start ?? span.start)
            let last = max(date, min(Self.lastMoment(before: span.end), period?.end ?? .distantFuture))
            // The first picture of a window can come a little after the window, so the end tells
            // of it too. A text can be held on behind another window, whose picture is not its own.
            guard try pictureOnScreen(at: date, ofSpan: span.id) == nil,
                  try !span.isWindow || pictureOnScreen(at: last, ofSpan: span.id) == nil,
                  try !isPictureBeingWritten(at: last) else { continue }
            return SearchMoment(place: .span(span.id, bundleID: span.bundleID), date: date, source: source)
        }
        return nil
    }

    /// How many of the latest times of a reading are looked at for one with no picture.
    private static let timesWithNoPicture = 20

    /// The picture of a time at which a span held. For a window in front only one of that
    /// window: the last picture of the window before it can be of the instant it came.
    func pictureOnScreen(at date: Date, ofSpan span: Int64) throws -> FrameReference? {
        guard let picture = try pictureOnScreen(at: date) else { return nil }
        let isOfAnother = try !database.query(
            """
            SELECT 1 FROM span JOIN frame ON frame.id = ?2
            WHERE span.id = ?1 AND span.kind = 'window' AND json_extract(span.value, '$.isFront') AND frame.windowSpanID IS NOT span.id
            """, [span, picture.id]
        ) { _ in true }.isEmpty
        return isOfAnother ? nil : picture
    }

    /// The picture of a time: of the window in front then, or, where no window was recorded,
    /// the last one before it with uninterrupted recording between them.
    func pictureOnScreen(at date: Date) throws -> FrameReference? {
        if let picture = try recordedPicture(at: date) { return picture }
        guard try frontWindows(from: date, to: date).isEmpty, let picture = try recordedFrames(at: [date])[date], picture.date <= date else { return nil }
        return try interruption(from: picture.date, to: date) == nil ? picture : nil
    }

    /// Whether the last picture taken by a time is in a movie that is not complete yet: of the
    /// window in front then, or, where no window was recorded, the last of any.
    private func isPictureBeingWritten(at date: Date) throws -> Bool {
        let active = try frontWindows(from: date, to: date).last
        let picture = try database.query(
            """
            SELECT frame.date, chunk.isSealed = 0 AND chunk.id NOT IN (SELECT value FROM json_each(?2)) FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID
            WHERE frame.date BETWEEN ?3 AND \(Self.lookingBack(from: "?1")) AND chunk.displayID = COALESCE(?4, chunk.displayID)
            ORDER BY frame.date DESC LIMIT 1
            """, [date, chunksSetAside, active?.startDate ?? .distantPast, active.map { Int64($0.displayID) }]
        ) { (date: $0.date(0), isBeingWritten: $0.bool(1)) }.first
        guard let picture, picture.isBeingWritten else { return false }
        return try interruption(from: picture.date, to: date) == nil
    }

    /// Seek to the first word of the latest viewable occurrence. The sentence can
    /// start before a matching stretch. Its picture can be older than both.
    /// A sentence said while the screen was not recorded, or whose pictures are gone, is
    /// given without a picture when no occurrence has one.
    private func spokenMoment(
        of readingID: Int64, periods: [DateInterval], source: WindowCondition.SQL, prefersPictures: Bool
    ) throws -> SearchMoment? {
        // The periods are sorted, disjoint stretches. Seek straight to each one
        // by start date and find sentences already in progress by the time tree.
        // Neither walk needs to read the sentences between two calls.
        typealias Sentence = (id: Int64, start: Date, end: Date, device: Int64, bundleID: String?)
        var cursor = (Date.distantFuture, Date.distantPast, Int64.min)
        var withNoPicture: SearchMoment?
        func next(since start: Date) throws -> Sentence? {
            let values: [(any SQLiteBindable)?] = [readingID, cursor.0, cursor.1, cursor.2, start] + source.bindings
            func read(_ row: SQLiteRow) -> Sentence { (row.integer(0), row.date(1), row.date(2), row.integer(3), row.optionalText(4)) }
            if let match = try database.query(
                """
                SELECT id, startDate, endDate, deviceID, json_extract(value, '$.bundleID') FROM span INDEXED BY span_reading
                WHERE json_extract(value, '$.reading') = ?1 AND kind = 'speech'
                    AND (startDate, endDate, id) < (?2, ?3, ?4) AND startDate >= ?5 AND endDate > startDate
                    AND \(source.sql)
                ORDER BY startDate DESC, endDate DESC, id DESC LIMIT 1
                """, values, map: read
            ).first { return match }
            guard start > .distantPast else { return nil }
            return try database.query(
                """
                SELECT span.id, span.startDate, span.endDate, deviceID, json_extract(value, '$.bundleID')
                FROM spanTime CROSS JOIN span ON span.id = spanTime.id
                WHERE spanTime.startDate <= ?5 AND spanTime.endDate >= ?5
                    AND span.startDate < ?5 AND span.endDate > ?5
                    AND kind = 'speech' AND json_extract(value, '$.reading') = ?1
                    AND (span.startDate, span.endDate, span.id) < (?2, ?3, ?4) AND \(source.sql)
                ORDER BY span.startDate DESC, span.endDate DESC, span.id DESC LIMIT 1
                """, values, map: read
            ).first
        }
        let now = Date()
        for period in periods.reversed() {
            try Task.checkCancellation()
            if cursor.0 >= period.end { cursor = (period.end, .distantPast, Int64.min) }
            while cursor.0 >= period.start, let sentence = try next(since: period.start) {
                try Task.checkCancellation()
                cursor = (sentence.start, sentence.end, sentence.id)
                // A sentence heard across two calls opens at its first word
                // inside either call, even when the later call found it.
                let first = periods.first { $0.end > sentence.start && $0.start < sentence.end }
                let date = max(sentence.start, first?.start ?? period.start)
                let picture = try speechPicture(at: date, on: sentence.device, now: now)
                guard let frame = picture.frame else {
                    if withNoPicture == nil, try !isPictureBeingWritten(at: date) {
                        withNoPicture = SearchMoment(
                            place: .span(sentence.id, bundleID: nil), date: date, source: .transcription,
                            speechID: sentence.id, playbackBundleID: sentence.bundleID
                        )
                        if !prefersPictures { return withNoPicture }
                    }
                    guard let before = picture.since else { return withNoPicture }
                    if before < cursor.0 { cursor = (before, .distantFuture, Int64.max) }
                    continue
                }
                return SearchMoment(
                    place: .frame(frame), date: date, source: .transcription, speechID: sentence.id, playbackBundleID: sentence.bundleID
                )
            }
        }
        return withNoPicture
    }

    /// The picture and the start of the stretch it shows, or the start of a gap.
    /// With no earlier recording a match has nowhere to open. A picture from before an
    /// interruption, however short, does not show what was on screen after it began.
    private func speechPicture(at date: Date, on deviceID: Int64, now: Date) throws -> (frame: FrameReference?, since: Date?) {
        let shown = try lastPictureAtSpeech(at: date, on: deviceID, now: now)
        guard let frame = shown.frame, let interruption = try interruption(from: frame.date, to: date) else { return shown }
        // Another display can have been the active one after the interruption began.
        return (nil, max(shown.since ?? interruption.startDate, interruption.startDate))
    }

    /// The first stretch without recording between a picture and a moment. The instant at which
    /// one begins still has its picture.
    private func interruption(from picture: Date, to date: Date) throws -> SpanRecord? {
        guard picture < date else { return nil }
        return try spans(from: picture, to: date, kinds: ActivityController.unrecordedKinds).first(where: ActivityController.isUnrecorded)
    }

    private func lastPictureAtSpeech(at date: Date, on deviceID: Int64, now: Date) throws -> (frame: FrameReference?, since: Date?) {
        let column = Self.frameColumnCount
        let picture = try database.query(Self.pictureAtSpeech, [date, deviceID, Self.unrecordedKinds]) { row in
            (frame: row.isNull(0) ? nil : Self.frameReference(row), start: row.date(column),
             end: row.isNull(column + 1) ? now : row.date(column + 1), paused: row.bool(column + 2))
        }.first
        // Stay on the indexed lookup while recording in the active window.
        if let picture, let frame = picture.frame, date <= picture.end, !picture.paused {
            return (frame, max(frame.date, picture.start))
        }
        let layout = try screenLayout(around: date, through: now)
        guard !layout.isEmpty, layout.start <= date, date <= layout.end else { return (nil, picture?.end) }
        let offset = layout.offset(for: date)
        if let detached = layout.detachedFrame(at: offset) {
            return (try frame(id: detached.id, on: deviceID), detached.date)
        }
        if let gap = layout.screenGap(containing: offset) { return (nil, layout.clockDate(at: gap.lowerBound)) }
        guard let picture, let frame = picture.frame else {
            let exact = try self.frame(exactlyAt: date, on: deviceID)
            return (exact, exact == nil ? picture?.start : date)
        }
        return (frame, max(frame.date, picture.start))
    }

    private func screenLayout(around date: Date, through now: Date) throws -> TimelineLayout {
        let reach = TimelineLayout.gapThreshold
        return try TimelineLayout.load(
            from: self, since: date - reach, through: min(date + reach, now), extending: nil, includeRecordedMoments: false
        )
    }

    private static let unrecordedKinds = StateReading.encoded(ActivityController.unrecordedKinds.sorted())

    /// Only the active display and its last sealed frame from this device. Look
    /// up pauses by the time tree, independent of the age of the sentence.
    private static var pictureAtSpeech: String {
        """
        SELECT \(frameColumns), active.startDate, active.endDate,
            EXISTS(SELECT 1 FROM spanTime CROSS JOIN span ON span.id = spanTime.id
                WHERE spanTime.startDate <= ?1 AND spanTime.endDate >= ?1
                    AND span.startDate <= ?1 AND (span.endDate IS NULL OR span.endDate >= ?1)
                    AND span.kind IN (SELECT value FROM json_each(?3)))
        FROM span AS active
        LEFT JOIN frame ON frame.id = (
            SELECT shown.id FROM \(viewableFrames)
            LEFT JOIN span AS room ON room.id = shown.windowSpanID
            WHERE shown.date <= \(lookingBack(from: "?1")) AND movie.displayID = json_extract(active.value, '$.displayID')
                AND (room.deviceID IS NULL OR room.deviceID = ?2)
            ORDER BY shown.date DESC LIMIT 1
        )
        LEFT JOIN chunk ON chunk.id = frame.chunkID
        LEFT JOIN span AS window ON window.id = frame.windowSpanID
        WHERE active.id = (
            SELECT id FROM span WHERE \(isFrontWindow) AND deviceID = ?2 AND startDate <= ?1 ORDER BY startDate DESC LIMIT 1
        )
        """
    }

    /// The moment each reading stands for: the last frame of the windows asked for that
    /// showed it, or the last moment such a window held it or was described by it, within the
    /// stretches when some are asked for. A reading with no such moment that can be viewed is left out.
    private func screenMoments(
        of readingIDs: [Int64], sources: [Int64: TextReading.Source], windows: WindowCondition, periods: [DateInterval]?
    ) throws -> [Int64: Candidate] {
        guard !readingIDs.isEmpty else { return [:] }
        let identifiers = Self.jsonArray(readingIDs)
        let now = Date()
        let during = SearchStretches.packed(periods)
        let shownWindow = windows.sql(span: "shownWindow", firstParameter: 3)
        var moments: [Int64: Candidate] = [:]
        let frames = try database.query(
            """
            SELECT \(Self.frameColumns), found.value FROM json_each(?1) AS found
            JOIN frame ON frame.id = (
                SELECT shown.id FROM \(Self.viewableFrames)
                \(windows.isEmpty ? "" : "LEFT JOIN span AS shownWindow ON shownWindow.id = shown.windowSpanID")
                WHERE shown.readingID = found.value AND \(SearchStretches.holds("shown.date", in: "?2")) AND \(shownWindow.sql)
                ORDER BY shown.id DESC LIMIT 1
            )
            \(Self.frameJoins)
            """,
            [identifiers, during] + shownWindow.bindings
        ) { (Self.frameReference($0), $0.integer(Self.frameColumnCount)) }
        for (frame, readingID) in frames { moments[readingID] = (frame, frame.date) }
        // A description must lead to a picture of the window itself. Visit the
        // matching spans in reverse order until one has a picture we can show.
        let descriptions = readingIDs.filter { sources[$0] == .window && moments[$0] == nil }
        if !descriptions.isEmpty {
            for (id, frame) in try titlePictures(
                of: descriptions, through: periods?.last?.end ?? .distantFuture, during: during, windows: windows, now: now
            ) { moments[id] = (frame, frame.date) }
        }
        let remaining = readingIDs.filter { moments[$0] == nil && sources[$0] != .recognition }
        guard !remaining.isEmpty else { return moments }
        let held = windows.sql(span: "held", firstParameter: 6, bundleID: WindowCondition.applicationBundleID)
        let document = windows.sql(span: "window", firstParameter: 6)
        let stretches = periods ?? [DateInterval(start: .distantPast, end: now)]
        for id in remaining {
            moments[id] = try heldPicture(of: id, in: stretches, during: during, held: held, document: document, now: now)
        }
        return moments
    }

    /// The last picture of each title, from the latest visit that has one.
    private func titlePictures(
        of descriptions: [Int64], through end: Date, during: Data, windows: WindowCondition, now: Date
    ) throws -> [(Int64, FrameReference)] {
        let front = windows.sql(span: "held", firstParameter: 5)
        return try database.query(
            """
            SELECT \(Self.frameColumns), found.value FROM json_each(?1) AS found
            JOIN frame ON frame.id = (
                SELECT choice.id FROM span AS held INDEXED BY span_reading
                CROSS JOIN frame AS choice ON choice.id = \(Self.lastPicture(of: "held", during: "?2"))
                WHERE json_extract(held.value, '$.reading') = found.value AND held.startDate <= ?4
                    AND held.kind = 'window' AND json_extract(held.value, '$.isFront') AND \(front.sql)
                    AND \(SearchStretches.meets("held.startDate", "COALESCE(held.endDate, ?3)", in: "?2"))
                ORDER BY held.startDate DESC, held.endDate DESC, held.id DESC LIMIT 1
            )
            \(Self.frameJoins)
            """,
            [Self.jsonArray(descriptions), during, now, end] + front.bindings
        ) { ($0.integer(Self.frameColumnCount), Self.frameReference($0)) }
    }

    /// Window text, background windows and playing items have no frame pointer.
    /// A still can show the observation without dating it. The match is at the
    /// observation or a later picture taken while the same text was held.
    private func heldPicture(
        of readingID: Int64, in periods: [DateInterval], during: Data, held: WindowCondition.SQL, document: WindowCondition.SQL, now: Date
    ) throws -> Candidate? {
        guard let last = periods.last else { return nil }
        var cursor = (last.end, Int64.max)
        // A song or a title can have thousands of times with no picture. The latest say enough.
        for _ in 0..<Self.orderLength {
            try Task.checkCancellation()
            let bindings: [(any SQLiteBindable)?] = [readingID, cursor.0, cursor.1, during, now]
            let spans = try database.query(
                """
                SELECT held.id, held.startDate, held.endDate, reading.descriptionID, json_extract(held.value, '$.bundleID'), held.kind = 'nowPlaying'
                FROM span AS held INDEXED BY span_reading JOIN reading ON reading.id = ?1
                WHERE json_extract(held.value, '$.reading') = ?1 AND (held.startDate, held.id) < (?2, ?3)
                    AND NOT COALESCE(json_extract(held.value, '$.isFront'), 0) AND \(held.sql)
                    AND \(SearchStretches.meets("held.startDate", "COALESCE(held.endDate, ?5)", in: "?4"))
                    AND (held.kind != 'window' OR json_extract(held.value, '$.bundleID') IS NULL OR json_extract(held.value, '$.bundleID') NOT IN (
                        SELECT json_extract(front.value, '$.bundleID') FROM span AS front
                        WHERE json_extract(front.value, '$.reading') = ?1 AND front.kind = 'window' AND json_extract(front.value, '$.isFront')
                            AND json_extract(front.value, '$.bundleID') IS NOT NULL AND \(SearchStretches.meets("front.startDate", "COALESCE(front.endDate, ?5)", in: "?4"))
                    ))
                ORDER BY held.startDate DESC, held.id DESC LIMIT 1
                """, bindings + held.bindings
            ) { row in
                (id: row.integer(0), start: row.date(1), end: row.isNull(2) ? now : Self.lastMoment(before: row.date(2)),
                 description: row.optionalInteger(3), app: row.optionalText(4), isPlay: row.bool(5))
            }
            guard let span = spans.first else { break }
            cursor = (span.start, span.id)
            for period in periods.reversed() where period.end >= span.start && period.start <= span.end {
                let through = min(period.end, span.end)
                if let description = span.description {
                    // The active page or display can change before the next
                    // accessibility read. Seek in the document read at the start
                    // instead of stepping through pictures from another page.
                    let values: [(any SQLiteBindable)?] = [description, span.app, span.start, period.start, through]
                    let pictures = try database.query(
                        """
                        SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
                        WHERE frame.windowSpanID = (
                            SELECT id FROM span WHERE json_extract(value, '$.reading') = ?1 AND \(Self.isFrontWindow)
                                AND json_extract(value, '$.bundleID') = ?2 AND startDate <= ?3 AND (endDate IS NULL OR endDate > ?3)
                            ORDER BY startDate DESC, id DESC LIMIT 1
                        ) AND MAX(frame.date, ?3) BETWEEN ?4 AND ?5 AND \(document.sql)
                        AND (frame.date >= ?3 OR frame.id = (
                            SELECT prior.id FROM frame AS prior WHERE prior.windowSpanID = frame.windowSpanID AND prior.date <= ?3
                            ORDER BY prior.id DESC LIMIT 1
                        ))
                        ORDER BY frame.id DESC LIMIT 1
                        """, values + document.bindings, map: Self.frameReference
                    )
                    if let frame = pictures.first { return (frame, max(frame.date, span.start)) }
                    continue
                }
                let first = max(period.start, span.start)
                // A picture taken while the text was held is shown at its own time
                // when its display was the active one, or when the active display
                // has no pictures. Before the first such picture, the moment of the
                // observation may still show an earlier one.
                let active = Self.activeDisplay(at: "frame.date")
                // A movie says that a display has pictures. For an agent only a permitted
                // picture says so: a movie can hold none.
                let pictured = Self.hiddenApps == nil
                    ? "SELECT 1 FROM chunk AS other WHERE other.displayID = \(active)"
                    : "SELECT 1 FROM chunk AS other CROSS JOIN frame AS shown ON shown.chunkID = other.id WHERE other.displayID = \(active)"
                let newest = try database.query(
                    """
                    SELECT frame.date FROM frame JOIN chunk ON chunk.id = frame.chunkID
                    WHERE frame.date BETWEEN ?1 AND \(Self.lookingBack(from: "?2")) AND (
                        chunk.displayID = COALESCE(\(active), chunk.displayID)
                        OR NOT EXISTS (\(pictured))
                    )
                    ORDER BY frame.date DESC LIMIT 1
                    """, [first, through]
                ) { $0.date(0) }.first
                let date = newest ?? (span.isPlay ? first : span.start)
                // What plays is not read off the screen, so within a period it is found at its beginning.
                // Ask for the picture as a moment does. One of another moment does not stand in for it.
                if date >= first, let frame = try pictureOnScreen(at: date) { return (frame, date) }
            }
        }
        return nil
    }

    /// The last picture of the window `span`, within the periods.
    private static func lastPicture(of span: String, during periods: String) -> String {
        """
            (SELECT shown.id FROM \(viewableFrames)
             WHERE shown.windowSpanID = \(span).id AND \(SearchStretches.holds("shown.date", in: periods))
             ORDER BY shown.id DESC LIMIT 1)
        """
    }

    /// The latest frame of each stretch a window asked for (any window, when none is asked
    /// for) was in front, within the stretches when some are given, newest first.
    /// - Parameter spanIDs: When given, only these windows' spans are looked at.
    private func latestFrameOfEachWindow(windows: WindowCondition, periods: [DateInterval]?, limit: Int, among spanIDs: [Int64]? = nil) throws -> [Candidate] {
        let latest = windows.sql(span: "latest", firstParameter: spanIDs == nil ? 3 : 4)
        return try database.query(
            """
            SELECT \(Self.frameColumns) FROM \(spanIDs == nil ? "" : "json_each(?3) AS asked JOIN") span AS latest \(spanIDs == nil ? "" : "ON latest.id = asked.value")
            JOIN frame ON frame.id = \(Self.lastPicture(of: "latest", during: "?1"))
            \(Self.frameJoins)
            WHERE latest.kind = 'window' AND \(latest.sql)
            ORDER BY frame.date DESC, frame.id DESC LIMIT ?2
            """,
            [SearchStretches.packed(periods), limit] + (spanIDs.map { [Self.jsonArray($0)] } ?? []) + latest.bindings
        ) {
            let frame = Self.frameReference($0)
            return (frame, frame.date)
        }
    }

    /// The same for every window of one period, for an agent, newest first. The frames lead to
    /// the windows from the end of the period back, a part of them at a time, until enough
    /// windows are found. A window's latest frame is looked for from its latest stored frame
    /// back, a part at a time too, so that a long window is never read in one.
    /// - Parameter partSize: How many frames are read while the library is held, hidden or not.
    func latestFrameOfEachWindow(
        in period: DateInterval, limit: Int, partSize: Int = permittedPartSize / 4, pause: @Sendable () async throws -> Void = pauseBetweenParts
    ) async throws -> [(frame: FrameReference, date: Date)] {
        guard limit > 0 else { return [] }
        var found: [Candidate] = [], seen = Set<Int64>()
        let start = period.start.timeIntervalSince1970
        var end = period.end.timeIntervalSince1970
        let stretches = SearchStretches.packed([period])
        while true {
            try Task.checkCancellation()
            // Past a hidden time in one step.
            end = try database.query("SELECT \(Self.lookingBack(from: "?1"))", [end]) { $0.double(0) }.first ?? end
            guard end >= start else { break }
            let first = try endOfPart("SELECT date FROM frame WHERE date >= ?1 AND date <= ?2 ORDER BY date DESC", [start, end], size: partSize) { $0.double(0) }
            let windows = try database.query(
                """
                SELECT DISTINCT shown.windowSpanID FROM \(Self.viewableFrames) JOIN span AS latest ON latest.id = shown.windowSpanID AND latest.kind = 'window'
                WHERE shown.date >= ?1 AND shown.date <= ?2
                """, [first ?? start, end]
            ) { $0.integer(0) }.filter { seen.insert($0).inserted }
            var inPart = partSize
            for window in windows {
                // From the window's latest stored frame back, to the first in the period.
                var last = Int64.max
                while true {
                    if inPart >= partSize {
                        try await pause()
                        inPart = 0
                    }
                    // The keys of a part, hidden frames too.
                    let size = partSize - inPart
                    let keys = try Self.$hiddenApps.withValue(nil) {
                        try database.query("SELECT id FROM frame WHERE windowSpanID = ?1 AND id < ?2 ORDER BY id DESC LIMIT ?3", [window, last, size]) {
                            $0.integer(0)
                        }
                    }
                    inPart += max(keys.count, 1)
                    let next = keys.count == size ? keys.last : nil
                    let frame = try database.query(
                        """
                        SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
                        WHERE frame.windowSpanID = ?1 AND frame.id < ?2 AND frame.id >= ?3 AND \(SearchStretches.holds("frame.date", in: "?4"))
                        ORDER BY frame.id DESC LIMIT 1
                        """, [window, last, next ?? .min, stretches], map: Self.frameReference
                    ).first
                    if let frame { found.append((frame, frame.date)) }
                    guard frame == nil, let next else { break }
                    last = next
                }
            }
            guard let first else { break }
            // Every frame of a window not found yet is from before this part. The latest
            // stored of a window's frames need not be the latest taken.
            let date = Date(timeIntervalSince1970: first)
            if found.count(where: { $0.date > date }) >= limit { break }
            end = first.nextDown
            try await pause()
        }
        return Array(found.sorted { $0.date != $1.date ? $0.date > $1.date : $0.frame.id > $1.frame.id }.prefix(limit))
    }

    /// The latest active window text.
    /// Search the last minute in index order. Across gaps the time tree finds
    /// older observations without walking every intervening change.
    private static let markerContentID = """
        COALESCE((
            SELECT recent.id FROM span AS recent
            WHERE recent.startDate BETWEEN marker.date - 60 AND marker.date
                AND recent.kind = '\(WindowContentSource.kind)' AND (recent.endDate IS NULL OR recent.endDate > marker.date)
            ORDER BY recent.startDate DESC, recent.id DESC LIMIT 1
        ), (
            SELECT content.id FROM spanTime AS edge CROSS JOIN span AS content ON content.id = edge.id
            WHERE edge.startDate <= marker.date AND edge.endDate >= marker.date
                AND content.kind = '\(WindowContentSource.kind)' AND content.startDate <= marker.date
                AND (content.endDate IS NULL OR content.endDate > marker.date)
            ORDER BY content.startDate DESC, content.id DESC LIMIT 1
        ))
        """

    /// The moments at markers, newest first, each with the frame shown at its time. With words,
    /// only those whose text holds every word: the text is what was recognized in that
    /// frame, what the window in front held at that time, and that window's description.
    private func momentsAtMarkers(
        holding terms: [String], windows: WindowCondition, periods: [DateInterval]?, limit: Int
    ) async throws -> [SearchMoment] {
        guard limit > 0 else { return [] }
        let window = windows.sql(span: "window", firstParameter: 2)
        let during: [(any SQLiteBindable)?] = [Self.jsonPeriods(periods)]
        // Seek one period directly. For several, collect the matching keys first
        // so a marker needs at most one picture lookup and visibility check.
        let dates: String
        if (periods?.count ?? 1) == 1 {
            dates = "marker.date BETWEEN json_extract(?1, '$[0][0]') AND json_extract(?1, '$[0][1]')"
        } else {
            dates = """
                marker.date IN (
                    SELECT picked.date FROM json_each(?1) AS during CROSS JOIN marker AS picked
                    WHERE \(Self.isInside("picked.date", "during"))
                )
                """
        }
        let pictured = try database.query(
            """
            SELECT \(Self.frameColumns), marker.date, frame.readingID, json_extract(window.value, '$.reading'), (
                SELECT json_extract(held.value, '$.reading') FROM span AS held
                WHERE held.id = \(Self.markerContentID)
            ), \(window.sql)
            FROM marker JOIN frame ON frame.id = (
                SELECT shown.id FROM frame AS shown
                JOIN chunk AS shownChunk ON shownChunk.id = shown.chunkID
                WHERE shown.date <= \(Self.lookingBack(from: "marker.date"))
                    AND shownChunk.displayID = COALESCE(\(Self.activeDisplay(at: "marker.date")), shownChunk.displayID)
                ORDER BY shown.date DESC, shown.id DESC LIMIT 1
            )
            \(Self.frameJoins)
            WHERE \(dates)
            ORDER BY marker.date DESC
            """,
            during + window.bindings
        ) { row -> (frame: FrameReference, date: Date, readings: [Int64], isInside: Bool) in
            let first = Self.frameColumnCount
            return (Self.frameReference(row), row.date(first), (1...3).compactMap { row.optionalInteger(first + $0) }, row.bool(first + 4))
        }.filter { try interruption(from: $0.frame.date, to: $0.date) == nil }
        var markers = pictured.filter(\.isInside).map { (moment: SearchMoment(place: .frame($0.frame), date: $0.date), readings: $0.readings) }
        // An agent is not told of a marker with no picture: the picture can be one it may not see.
        if Self.hiddenApps == nil {
            let datesWithPicture = Set(pictured.map(\.date))
            let others = try database.query("SELECT marker.date FROM marker WHERE \(dates)", during) { $0.date(0) }
            for date in others where !datesWithPicture.contains(date) {
                guard try !isPictureBeingWritten(at: date) else { continue }
                let bindings: [(any SQLiteBindable)?] = [date, try frontWindows(from: date, to: date).last?.id]
                let inside = windows.sql(span: "window", firstParameter: 3)
                markers += try database.query(
                    """
                    SELECT json_extract(window.value, '$.bundleID'), json_extract(window.value, '$.reading'), (
                        SELECT json_extract(held.value, '$.reading') FROM span AS held
                        WHERE held.id = \(Self.markerContentID)
                    )
                    FROM (SELECT ?1 AS date) AS marker LEFT JOIN span AS window ON window.id = ?2
                    WHERE \(inside.sql)
                    """, bindings + inside.bindings
                ) { row in
                    let app = row.optionalText(0).flatMap { $0.isEmpty ? nil : $0 }
                    return (moment: SearchMoment(place: .marker(date, bundleID: app), date: date), readings: (1...2).compactMap { row.optionalInteger($0) })
                }
            }
            markers.sort { $0.moment.date > $1.moment.date }
        }
        // Two markers on the same frame can have different window text. Test
        // each marker before counting its frame toward the result limit.
        func distinct(where matches: (Int) -> Bool) -> [SearchMoment] {
            var seen = Set<SearchResult.ID>()
            var results: [SearchMoment] = []
            for index in markers.indices where matches(index) {
                let moment = markers[index].moment
                guard seen.insert(moment.id).inserted else { continue }
                results.append(moment)
                if results.count == limit { break }
            }
            return results
        }
        guard !terms.isEmpty else { return distinct { _ in true } }
        // The words of a marker's moment may stand in any entry that any of its readings shows.
        let uses = try database.query(
            """
            SELECT use.readingID, use.entryID FROM json_each(?1) AS asked JOIN readingPassage AS use ON use.readingID = asked.value
            WHERE use.entryID IS NOT NULL
            UNION ALL
            SELECT entry.descriptionID, entry.id FROM json_each(?1) AS asked JOIN entry ON entry.descriptionID = asked.value
            WHERE entry.passageID IS NULL
            """,
            [Self.jsonArray(Array(Set(markers.flatMap(\.readings))))]
        ) { ($0.integer(0), $0.integer(1)) }
        var held: [Int: Set<Int>] = [:]
        for (word, term) in terms.enumerated() {
            let entries = try await wordIndex.entries(
                holding: term, asPrefix: word == terms.count - 1, among: Array(Set(uses.map(\.1))), in: self
            )
            let readings = Set(uses.filter { entries[$0.1] != nil }.map(\.0))
            for (index, marker) in markers.enumerated() where !readings.isDisjoint(with: marker.readings) { held[index, default: []].insert(word) }
        }
        return distinct { held[$0]?.count == terms.count }
    }

    /// Identifiers as one JSON array, so that a statement is the same whatever their number.
    private static func jsonArray(_ identifiers: [Int64]) -> String {
        "[" + identifiers.map(String.init).joined(separator: ",") + "]"
    }

    /// Stretches of time as one JSON array of their starts and ends, as dates are stored, so
    /// that a statement is the same whatever their number; one stretch of all time for `nil`.
    nonisolated static func jsonPeriods(_ periods: [DateInterval]?) -> String {
        let periods = periods ?? [DateInterval(start: .distantPast, end: .distantFuture)]
        return "[" + periods.map { "[\($0.start.timeIntervalSince1970),\($0.end.timeIntervalSince1970)]" }.joined(separator: ",") + "]"
    }

    /// The SQL that holds when `column` falls in the stretch `period`, a row of `json_each`
    /// over `jsonPeriods(_:)`. Joined to a table of dates, it reads each stretch by the index.
    private static func isInside(_ column: String, _ period: String) -> String {
        "\(column) BETWEEN json_extract(\(period).value, '$[0]') AND json_extract(\(period).value, '$[1]')"
    }

    /// The constant of reciprocal rank fusion: how quickly an order's vote falls with position
    /// (60, as published by Cormack, Clarke and Büttcher, 2009).
    private static let fusionOffset = 60
    /// How many each order brings into the merge: entries by words, entries by meaning
    /// and pictures alike.
    static let orderLength = 100
    /// How many of the first moments found by text are shown where the passage that led to
    /// them is (`screensShowing`): those whose results the ranking model judges, which are
    /// the first an AI app is given and the first the search panel shows.
    static let placedByPassage = RerankedOrder.resultDepth
    /// Gives the scope of a search once it is worked out (`nil` for the whole library).
    typealias Scope = @Sendable () async throws -> SearchScope?
    /// How many keys' rows can be read in a pass over a whole table for the cost of looking
    /// up one key. Measured on a library of 60,000 frames, for `readingPassage` and
    /// `framePicture` (a few rows for each key): the two ways cost the same when about a
    /// third of the keys are asked for.
    private static let scanCostOfALookUp: Double = 3

    /// A picture match at or above this probability, the picture model's own point between
    /// "belongs to the query" and "does not", joins the merged order; one below it follows.
    static let surePictureProbability: Float = 0.5

    /// How many of the latest accepted search results a new one is compared with.
    private static let lookAlikeLookback = 20
    /// How many entries of the rarest query word seed cross-passage reading conjunction.
    private static let crossPassageSeedLimit = 200
    /// How many candidate multi-passage readings are scored per multi-word search.
    private static let crossPassageReadingLimit = 256
    /// Maximum passage-position span (`maxPos - minPos`, i.e. 3 consecutive passages, about one
    /// visible screenful) across which terms may join in a scrolled `.accessibility` reading.
    private static let crossPassageWindowSpan = 2
    /// Maximum disjoint seed windows inspected per `.accessibility` reading.
    private static let crossPassageMaxSeedWindows = 4

    func statistics() throws -> LibraryStatistics {
        let earliest = try database.query(
            "SELECT MIN(startDate) FROM (SELECT MIN(date) AS startDate FROM frame UNION ALL SELECT MIN(startDate) FROM sound)"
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

    // MARK: Entries

    /// Brings the index of the entries' words up to date, so that the next search does
    /// not have to.
    func indexWords() async throws {
        try await wordIndex.bringUpToDate(with: self)
    }

    /// Brings the index of the entries' words up to date and takes the words that only
    /// deleted entries held out of its files, or of the old ones among them.
    func removeDeletedWords(rewriting rewrites: WordIndexRewrites) async throws {
        try await wordIndex.removeDeletedWords(with: self, rewriting: rewrites)
    }

    /// How far the index of words has come, while it lacks so many entries that searches
    /// are answered without them; `nil` when searches see every entry.
    func wordIndexProgress() async -> WordIndex.Progress? {
        await wordIndex.progress
    }

    func entryCount(after identifier: Int64) throws -> Int {
        if identifier == 0 {
            return Int(try database.query("SELECT COUNT(*) FROM entry") { $0.integer(0) }.first ?? 0)
        }
        return Int(try database.query("SELECT COUNT(*) FROM entry WHERE id > ?", [identifier]) { $0.integer(0) }.first ?? 0)
    }

    /// Count both sides of the same comparison in one turn. A removal since
    /// then may have retired entries that still appear in the pending lists.
    func vectorProgress(
        through last: Int64, checkedRemovals: Int, waiting: [Int64], recent: [Int64]
    ) throws -> (done: Int, total: Int, removals: Int, retired: Set<Int64>) {
        let total = try entryCount(after: 0)
        let newer = try entryCount(after: last)
        var retired = Set<Int64>()
        let missing = waiting.count + recent.count
        if entryRemovalCount != checkedRemovals, missing > 0 {
            if let changes = progressChanges, changes.since <= checkedRemovals {
                // Both lists are sorted. Look only for changed identifiers.
                let candidates = changes.entries.filter {
                    SemanticIndex.position(of: $0, in: waiting) != nil || SemanticIndex.position(of: $0, in: recent) != nil
                }
                retired = try candidates.subtracting(survivingEntries(candidates, since: checkedRemovals))
            } else {
                for list in [waiting, recent] where !list.isEmpty {
                    retired.formUnion(try database.query(
                        "SELECT value FROM json_each(?) WHERE NOT EXISTS (SELECT 1 FROM entry WHERE id = value)",
                        [Self.jsonArray(list)]
                    ) { $0.integer(0) })
                }
            }
        }
        progressChanges = missing > retired.count ? (entryRemovalCount, []) : nil
        return (max(0, total - newer - missing + retired.count), total, entryRemovalCount, retired)
    }

    /// A reading can change while the model is processing its old passages.
    func survivingEntries(_ identifiers: Set<Int64>, since removals: Int) throws -> Set<Int64> {
        guard entryRemovalCount != removals, !identifiers.isEmpty else { return identifiers }
        return Set(try database.query(
            "SELECT id FROM entry WHERE id IN (SELECT value FROM json_each(?))",
            [Self.jsonArray(Array(identifiers))]
        ) { $0.integer(0) })
    }

    /// How far the entries have come, for a store made from them: the highest identifier an
    /// entry has had, and how many times entries were deleted. The changes gathered are
    /// committed first, and the store is given the entries up to these marks only
    /// (`entryTexts(after:upTo:limit:)`): an entry that is lost when the app stops without
    /// notice gives its identifier to the next one, and a store that held it would take
    /// its words or its vector for the other's.
    func entryMarks() throws -> WordIndex.Marks {
        try commit()
        let last = try database.query("SELECT seq FROM sqlite_sequence WHERE name = 'entry'") { $0.integer(0) }.first ?? 0
        return WordIndex.Marks(lastIdentifier: last, removalCount: entryRemovalCount)
    }

    /// The text of the entries after an identifier and up to another, in order.
    func entryTexts(after identifier: Int64, upTo last: Int64, limit: Int) throws -> [EntryText] {
        try entryTexts("WHERE entry.id > ? AND entry.id <= ? ORDER BY entry.id LIMIT ?", [identifier, last, limit])
    }

    /// The text of each of the entries that is still there.
    func entryTexts(identifiers: [Int64]) throws -> [EntryText] {
        try entryTexts("JOIN json_each(?) AS asked ON asked.value = entry.id", [Self.jsonArray(identifiers)])
    }

    func entryIdentifiers(after identifier: Int64, upTo last: Int64, limit: Int) throws -> [Int64] {
        try database.query("SELECT id FROM entry WHERE id > ? AND id <= ? ORDER BY id LIMIT ?", [identifier, last, limit]) { $0.integer(0) }
    }

    /// Entries with the parts of their text: the title, address and file of each one's
    /// document, each kept as a passage of the description, its own passage, and the names
    /// of the apps whose windows showed the document. The entries name their passages, and
    /// the text of all of them is read at once.
    /// - Parameter chosen: The rest of the statement, which says which entries and in what order.
    private func entryTexts(_ chosen: String, _ bindings: [(any SQLiteBindable)?]) throws -> [EntryText] {
        let entries = try database.query(
            """
            SELECT entry.id, \(Self.descriptionPart(.title)), \(Self.descriptionPart(.address)), \(Self.descriptionPart(.document)), entry.passageID,
                entry.descriptionID
            FROM entry \(chosen)
            """,
            bindings
        ) { row in (id: row.integer(0), parts: (1...4).map { row.optionalInteger($0) }, description: row.optionalInteger(5)) }
        let texts = try passageTexts(Set(entries.flatMap { $0.parts.compactMap(\.self) }))
        let applications = try applicationNames(ofDescriptions: Set(entries.compactMap(\.description)))
        return try entries.map { entry in
            let parts = try entry.parts.map { passage -> String? in
                guard let passage else { return nil }
                guard let text = texts[passage] else { throw ValueBlocks.MissingValue(table: BlockedColumn.passageText.recent, row: passage) }
                return text
            }
            return EntryText(
                id: entry.id, title: parts[0], address: parts[1], document: parts[2], passage: parts[3],
                applications: entry.description.flatMap { applications[$0]?.names } ?? [],
                applicationIDs: entry.description.flatMap { applications[$0]?.identifiers } ?? []
            )
        }
    }

    /// The newest span of any kind, or 0 when there is none: spans are numbered as they are
    /// stored, so a window stored later has a higher number.
    func newestSpan() throws -> Int64 {
        try database.query("SELECT MAX(id) FROM span") { $0.optionalInteger(0) }.first.flatMap(\.self) ?? 0
    }

    /// The entries of each document that a window span after `mark`, and up to `newest`,
    /// showed in an app that had not shown it before, although another app had. An entry is
    /// made only after its document's first window, so the first app's name is in every one.
    func entriesOfDocumentsShownInAnotherApplication(windowsAfter mark: Int64, through newest: Int64) throws -> [Int64] {
        try database.query(
            """
            WITH shown AS (
                SELECT DISTINCT json_extract(window.value, '$.reading') AS description
                FROM span AS window
                WHERE window.id > ?1 AND window.id <= ?2 AND window.kind = 'window' AND json_extract(window.value, '$.reading') IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM span AS before WHERE json_extract(before.value, '$.reading') = json_extract(window.value, '$.reading')
                            AND before.kind = 'window' AND before.id < window.id
                    )
                    AND NOT EXISTS (
                        SELECT 1 FROM span AS before WHERE json_extract(before.value, '$.reading') = json_extract(window.value, '$.reading')
                            AND before.kind = 'window' AND before.id < window.id
                            AND json_extract(before.value, '$.applicationName') IS json_extract(window.value, '$.applicationName')
                            AND json_extract(before.value, '$.bundleID') IS json_extract(window.value, '$.bundleID')
                    )
            )
            SELECT entry.id FROM shown JOIN entry ON entry.descriptionID = shown.description ORDER BY entry.id
            """,
            [mark, newest]
        ) { $0.integer(0) }
    }

    /// The entries, up to `last`, of each document whose windows went or changed since the
    /// index of words last acknowledged it, and the number of the newest note read; `nil` when
    /// no document waits. An entry above `last` is given to the index later, with the names
    /// as they are then.
    func entriesOfDocumentsWithChangedApplications(upTo last: Int64) throws -> (entries: [Int64], through: Int64)? {
        guard let through = try database.query("SELECT MAX(id) FROM documentApplicationChange", map: { $0.optionalInteger(0) }).first ?? nil else {
            return nil
        }
        let entries = try database.query(
            """
            SELECT entry.id FROM documentApplicationChange AS changed CROSS JOIN entry ON entry.descriptionID = changed.readingID
            WHERE changed.id <= ?1 AND entry.id <= ?2 ORDER BY entry.id
            """,
            [through, last]
        ) { $0.integer(0) }
        return (entries, through)
    }

    /// Acknowledges the notes up to `through`, once the index of words has committed their
    /// entries again. A note made meanwhile has a higher number and stays.
    func finishedApplicationChanges(through: Int64) throws {
        try change { try database.run("DELETE FROM documentApplicationChange WHERE id <= ?", through) }
    }

    /// Each recorded name once, in order, and the identifiers of all apps that gave
    /// the description a name. Two apps can have the same name, and an app that was
    /// renamed is found by the name its window kept.
    private func applicationNames(ofDescriptions descriptions: Set<Int64>) throws -> [Int64: (names: [String], identifiers: Set<String>)] {
        guard !descriptions.isEmpty else { return [:] }
        var applications: [Int64: (names: [String], identifiers: Set<String>)] = [:]
        _ = try database.query(
            """
            SELECT json_extract(window.value, '$.reading'), json_extract(window.value, '$.applicationName'), json_extract(window.value, '$.bundleID')
            FROM json_each(?) AS asked JOIN span AS window ON json_extract(window.value, '$.reading') = asked.value
            WHERE window.kind = 'window'
            GROUP BY 1, 2, 3 ORDER BY 1, 2
            """,
            [Self.jsonArray(Array(descriptions))]
        ) { row in
            guard let name = ApplicationAppearance.displayName(row.optionalText(1)) else { return }
            let description = row.integer(0)
            // Keep each name once, in SQLite's order. Either app can keep it.
            if applications[description]?.names.last?.utf8.elementsEqual(name.utf8) != true {
                applications[description, default: ([], [])].names.append(name)
            }
            if let identifier = ExcludedApps.reportedIdentifier(row.optionalText(2)) {
                applications[description, default: ([], [])].identifiers.insert(identifier)
            }
        }
        return applications
    }

    /// The passage that is one part of an entry's description, in SQL.
    private static func descriptionPart(_ part: TextReading.Part) -> String {
        "(SELECT use.passageID FROM readingPassage AS use WHERE use.readingID = entry.descriptionID AND use.part = \(part.rawValue))"
    }

    func passages(identifiers: [Int64]) throws -> [(id: Int64, text: String)] {
        try database.query(
            "SELECT passage.id, \(BlockedColumn.passageText.value(of: "passage.id")) FROM json_each(?) AS asked JOIN passage ON passage.id = asked.value",
            [Self.jsonArray(identifiers)]
        ) { ($0.integer(0), $0.text(1)) }
    }

    /// The hash of each passage that is still there, by its row. A passage may be asked for more than once.
    func passageHashes(identifiers: [Int64]) throws -> [Int64: Data] {
        Dictionary(try database.query(
            "SELECT passage.id, passage.hash FROM json_each(?) AS asked JOIN passage ON passage.id = asked.value",
            [Self.jsonArray(identifiers)]
        ) { ($0.integer(0), $0.data(1)) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Pictures

    /// Makes the stored pictures those that `provenance` makes, their vectors coded by `ranges`.
    ///
    /// Vectors made by another encoder cannot be ranked with new ones: the pictures are deleted, and every frame waits to
    /// be looked at. Pictures that another finder found stay, and each frame that was looked at, or could not be read, waits to be looked at
    /// again. Those of a finder shown to find the same are as good as new, and no frame waits for them.
    func preparePictures(for provenance: PictureProvenance, ranges: VectorRanges) throws {
        func stored(_ property: String) throws -> String? {
            try database.query("SELECT value FROM property WHERE name = ?", [property]) { $0.text(0) }.first
        }
        // The folder of the vectors keeps the name it was made with.
        var name = provenance.vectors.description
        let regions = try stored("pictureProvenance")
        if let vectors = try stored("pictureVectorProvenance"), provenance.makesVectors(of: vectors) {
            name = vectors
            if regions != provenance.regions.description {
                try change {
                    if !provenance.findsPictures(of: regions) {
                        try database.run(
                            "UPDATE frame SET pictureState = ? WHERE pictureState IN (?, ?)",
                            FramePictureState.lookedAtByEarlierVersion.rawValue, FramePictureState.lookedAt.rawValue, FramePictureState.unreadable.rawValue
                        )
                    }
                    try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('pictureProvenance', ?)", provenance.regions.description)
                }
            }
        } else {
            pictureVectors = nil
            try change {
                try database.execute("DELETE FROM picture")
                try hashes.pictures.rowsWereDeleted()
                try database.run("UPDATE frame SET pictureState = ? WHERE pictureState != ?", FramePictureState.notLookedAt.rawValue, FramePictureState.notLookedAt.rawValue)
                try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('pictureProvenance', ?), ('pictureVectorProvenance', ?)", provenance.regions.description, name)
            }
            replacedPictures = ([], [])
            try giveBackFreePages()
        }
        let others = (try? FileManager.default.contentsOfDirectory(at: location.pictureVectorsDirectory, includingPropertiesForKeys: nil)) ?? []
        for other in others where other.lastPathComponent != name { try? FileManager.default.removeItem(at: other) }
        if pictureVectors?.ranges != ranges {
            pictureVectors = try VectorStore(
                directory: location.pictureVectorsDirectory.appending(path: name, directoryHint: .isDirectory), format: .rangedBytes,
                dimension: ranges.dimension, ranges: ranges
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
        try removeVectors(besides: known, from: pictureVectors)
        let lost = known.subtracting(stored)
        guard !lost.isEmpty else { return }
        logger.error("\(lost.count) pictures had no vector and are made again.")
        try change {
            for id in lost {
                try database.run(
                    "UPDATE frame SET pictureState = ? WHERE id IN (SELECT frameID FROM framePicture WHERE pictureID = ?)",
                    FramePictureState.notLookedAt.rawValue, id
                )
                try database.run("DELETE FROM picture WHERE id = ?", id)
            }
            try hashes.pictures.rowsWereDeleted()
        }
    }

    /// Removes the vectors whose picture is gone for good. Those replaced in the transaction under way can come back.
    private func removeVectors(besides known: Set<Int64>, from pictureVectors: VectorStore) throws {
        try removeForGood(pictureVectors.storedIdentifiers.subtracting(known).subtracting(replacedPictures.uncommitted), from: pictureVectors)
        replacedPictures.committed = []
        // Pictures of the transaction under way can still be undone.
        vectorsWithoutPicture = database.isAutocommit ? .none : .whenUndone
    }

    /// Removes vectors whose pictures' deletion was committed. The commit reaches the disk first: a failure of power that
    /// undid it would leave the pictures without their vectors.
    private func removeForGood(_ identifiers: Set<Int64>, from pictureVectors: VectorStore) throws {
        if !identifiers.isEmpty { try flushLogOfWrites() }
        try pictureVectors.remove(identifiers: identifiers)
    }

    /// Notes that frames got other pictures than they had, for the searches under way.
    private func noteFramesGivenPictures(_ frames: [Int64]) {
        framesGivenPictures.count += frames.count
        framesGivenPictures.last += frames
        if framesGivenPictures.last.count >= 2 * Self.framesGivenPicturesKept {
            framesGivenPictures.last.removeFirst(framesGivenPictures.last.count - Self.framesGivenPicturesKept)
        }
    }

    /// The pictures' vectors, without any whose picture was undone.
    private func pictureVectorsInUse() throws -> VectorStore? {
        if vectorsWithoutPicture == .some, let pictureVectors {
            try removeVectors(besides: Set(try database.query("SELECT id FROM picture") { $0.integer(0) }), from: pictureVectors)
        }
        return pictureVectors
    }

    /// Which of the hashes belong to pictures that are stored.
    func knownPictures(amongHashes hashes: [Data]) throws -> Set<Data> {
        var known = Set<Data>()
        for hash in Set(hashes) where try self.hashes.pictures.row(withHash: hash) != nil {
            known.insert(hash)
        }
        return known
    }

    /// Records the pictures a frame shows, each picture once in the library, and that the
    /// frame was looked at. They take the place of those it had, in one change, and a picture that no frame shows any more
    /// goes. A picture given without its vector must be stored already; when one is not, because its last frame was
    /// deleted meanwhile, nothing changes and the frame goes on waiting.
    func setPictures(_ pictures: [FramePicture], forFrame frameID: Int64) throws {
        guard let pictureVectors else { throw PictureStorageError.notPrepared }
        let vectorSize = pictureVectors.dimension
        guard pictures.allSatisfy({ $0.vector == nil || $0.vector?.count == vectorSize }) else { throw PictureStorageError.vectorOfAnotherSize }
        try change(commit: .gathered, scope: .frame(frameID)) {
            // Pictures of a frame deleted while they were found are not stored.
            guard try frameExists(frameID) else { return }
            var identifiers: [Data: Int64] = [:]
            var unknown: [Data: Data] = [:]
            for picture in pictures where identifiers[picture.hash] == nil {
                identifiers[picture.hash] = try hashes.pictures.row(withHash: picture.hash)
                if identifiers[picture.hash] == nil, let vector = picture.vector { unknown[picture.hash] = vector }
            }
            guard pictures.allSatisfy({ identifiers[$0.hash] != nil || unknown[$0.hash] != nil }) else { return }
            let former = try database.query("SELECT DISTINCT pictureID FROM framePicture WHERE frameID = ?", [frameID]) { $0.integer(0) }
            var new: [(identifier: Int64, vector: Data)] = []
            try database.run("DELETE FROM framePicture WHERE frameID = ?", frameID)
            for picture in pictures {
                let id: Int64
                if let known = identifiers[picture.hash] {
                    id = known
                } else {
                    id = try nextPictureID()
                    try database.run("INSERT INTO picture (id, hash) VALUES (?, ?)", id, picture.hash)
                    try hashes.pictures.add(row: id, hash: picture.hash)
                    identifiers[picture.hash] = id
                    if let vector = unknown[picture.hash] { new.append((id, vector)) }
                }
                try database.run(
                    "INSERT OR IGNORE INTO framePicture (frameID, pictureID, box) VALUES (?, ?, ?)", frameID, id, FramePicture.packed(picture.box)
                )
            }
            let replaced = former.isEmpty ? [] : try database.query(
                """
                DELETE FROM picture WHERE id IN (SELECT value FROM json_each(?))
                    AND NOT EXISTS (SELECT 1 FROM framePicture WHERE framePicture.pictureID = picture.id)
                RETURNING id, hash
                """, [Self.jsonArray(former)]
            ) { (row: $0.integer(0), hash: $0.data(1)) }
            hashes.pictures.rowsWereDeleted(replaced)
            try database.run("UPDATE frame SET pictureState = ? WHERE id = ?", FramePictureState.lookedAt.rawValue, frameID)
            // Last, when nothing else of the change can fail: the files do not undo with it.
            if !new.isEmpty, vectorsWithoutPicture == .none { vectorsWithoutPicture = .whenUndone }
            try pictureVectors.append(new)
            replacedPictures.uncommitted.formUnion(replaced.map(\.row))
            noteFramesGivenPictures([frameID])
        }
    }

    /// A number that no picture had before, undone or not.
    private func nextPictureID() throws -> Int64 {
        let last = try lastPictureID ?? max(
            database.query("SELECT seq FROM sqlite_sequence WHERE name = 'picture'") { $0.integer(0) }.first ?? 0,
            pictureVectors?.storedIdentifiers.max() ?? 0
        )
        lastPictureID = last + 1
        return last + 1
    }

    func setPictureState(_ state: FramePictureState, forFrame frameID: Int64) throws {
        try change(commit: .gathered) { try database.run("UPDATE frame SET pictureState = ? WHERE id = ?", state.rawValue, frameID) }
    }

    /// Notes the picture state of frames that were looked up in the chunk file at
    /// `chunkRelativePath` and decoded from it. A frame whose chunk was written again since is
    /// in another file (`deleteRecordings(ofApps:)`) and keeps its state.
    func setPictureState(_ state: FramePictureState, forFrames frameIDs: [Int64], readFrom chunkRelativePath: String) throws {
        try change(commit: .gathered) {
            try database.run(
                "UPDATE frame SET pictureState = ? WHERE id IN (SELECT value FROM json_each(?)) AND \(Self.isInChunkFile("?"))",
                state.rawValue, Self.jsonArray(frameIDs), chunkRelativePath
            )
        }
    }

    /// Frames in sealed chunks that wait to be looked at for pictures, from one chunk, in the
    /// order the chunk holds them, so that the chunk is decoded once for all of them: the
    /// chunk that holds the newest that nobody looked at, or, when there is none, the newest that an earlier version
    /// looked at. With `since`, only frames captured from then on that nobody looked at count: the others have pictures
    /// to find, and nobody waits for them.
    func framesAwaitingPictures(limit: Int, since: Date? = nil, skipping skipped: [Int64] = []) throws -> [FrameReference] {
        let bound = Self.frameBound(since, skipping: skipped)
        // The background queue can stop at the first waiting picture in ID order.
        // With a cutoff that scan can visit every old picture when no recent one waits.
        let join = since == nil ? "CROSS JOIN" : "INDEXED BY frame_date CROSS JOIN"
        // The first is word for word that of the partial index `frame_awaitingPictures`.
        let waits = since == nil ? "frame.pictureState IN (0, 3)" : "frame.pictureState = 0"
        return try database.query(
            """
            SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
            WHERE \(waits) \(bound.condition) AND frame.chunkID = (
                SELECT frame.chunkID FROM frame \(join) chunk ON chunk.id = frame.chunkID AND chunk.isSealed = 1
                WHERE \(waits) \(bound.condition) ORDER BY frame.pictureState, frame.id DESC LIMIT 1
            )
            ORDER BY frame.chunkIndex LIMIT ?
            """,
            bound.values + bound.values + [limit as (any SQLiteBindable)?],
            map: Self.frameReference
        )
    }

    /// How many frames were looked at for pictures, out of how many there are. One that waits to be
    /// looked at again does not count, though its pictures are found: there is work left.
    func pictureProgress() throws -> (lookedAt: Int, total: Int) {
        try database.query(
            """
            SELECT (SELECT COUNT(*) FROM frame) - (SELECT COUNT(*) FROM frame WHERE pictureState IN (0, 3)), (SELECT COUNT(*) FROM frame)
                - (SELECT COUNT(*) FROM frame WHERE chunkID IN (SELECT value FROM json_each(?)) AND pictureState IN (0, 3))
            """,
            [chunksSetAside]
        ) {
            (Int($0.integer(0)), Int($0.integer(1)))
        }.first ?? (0, 0)
    }


    /// The pictures most like `query`, the vector of a description, best first, each with the
    /// cosine of the two vectors. With `among`, only those pictures are ranked.
    func pictures(nearestTo query: [Float], limit: Int, among allowed: IdentifierSet? = nil) throws -> [(pictureID: Int64, cosine: Float)] {
        // A search goes on when they cannot be removed now.
        guard let pictureVectors = (try? pictureVectorsInUse()) ?? pictureVectors else { return [] }
        // For an agent the pictures as near as the last are all given (`PictureSearch`).
        // A replaced picture is shown by no frame, and takes no place from another. An agent's search is always kept to
        // some pictures, and its limit stays what was asked for.
        let replaced = replacedPictures.committed.union(replacedPictures.uncommitted)
        var allowed = allowed
        if allowed != nil { for id in replaced { allowed?.remove(id) } }
        let nearest = pictureVectors.nearest(
            to: query, limit: allowed == nil ? limit + replaced.count : limit, among: allowed, keepingTies: Self.hiddenApps != nil
        )
        if pictureVectors.hasDamage {
            let removed = try pictureVectors.verify()
            logger.error("Removed \(removed) vectors of pictures that were not what was written.")
            try reconcilePictureVectors()
        }
        guard allowed == nil else { return nearest.map { ($0.identifier, $0.score) } }
        return nearest.filter { !replaced.contains($0.identifier) }.prefix(limit).map { ($0.identifier, $0.score) }
    }

    /// The pictures of `scope` most like `query`, best first, each with the frames that show it (`appearances`). Both are read
    /// in one step, so that no frame gets other pictures between them. One that got others since the scope was worked
    /// out is found by those, except by an agent, who is given only what was permitted when the scope was worked out.
    func pictures(
        nearestTo query: [Float], limit: Int, in scope: SearchScope?, appearanceLimit: Int
    ) throws -> [(pictureID: Int64, cosine: Float, appearances: [PictureAppearance])] {
        let windows = scope?.windows ?? WindowCondition()
        var allowed = scope?.pictures
        if let scope, allowed != nil, Self.hiddenApps == nil, framesGivenPictures.count > scope.pictureChangeCount {
            let changed = framesGivenPictures.last.suffix(framesGivenPictures.count - scope.pictureChangeCount)
            let window = windows.sql(span: "window", firstParameter: 3)
            _ = try database.query(
                """
                SELECT shown.pictureID FROM json_each(?1) AS changed CROSS JOIN frame ON frame.id = changed.value
                CROSS JOIN framePicture AS shown ON shown.frameID = frame.id \(Self.frameJoins)
                WHERE \(SearchStretches.holds("frame.date", in: "?2")) AND \(window.sql)
                """,
                [Self.jsonArray(Array(Set(changed))), SearchStretches.packed(scope.periods)] + window.bindings
            ) { allowed?.insert($0.integer(0)) }
        }
        let nearest = try pictures(nearestTo: query, limit: limit, among: allowed)
        let seen = try appearances(ofPictures: nearest.map(\.pictureID), windows: windows, periods: scope?.periods, limit: appearanceLimit)
        return nearest.map { ($0.pictureID, $0.cosine, seen[$0.pictureID] ?? []) }
    }

    /// The frames in sealed chunks that show each picture, the latest first, `limit` at most
    /// for each: of the windows asked for (any window, when none is asked for), within the
    /// stretches when some are given.
    func appearances(
        ofPictures pictureIDs: [Int64], windows: WindowCondition = WindowCondition(), periods: [DateInterval]? = nil, limit: Int
    ) throws -> [Int64: [PictureAppearance]] {
        var appearances: [Int64: [PictureAppearance]] = [:]
        let window = windows.sql(span: "window", firstParameter: 4)
        for pictureID in pictureIDs {
            appearances[pictureID] = try database.query(
                """
                SELECT \(Self.frameColumns), shown.box FROM framePicture AS shown JOIN frame ON frame.id = shown.frameID \(Self.frameJoins)
                WHERE shown.pictureID = ?1 AND \(SearchStretches.holds("frame.date", in: "?2")) AND \(window.sql)
                ORDER BY shown.frameID DESC LIMIT ?3
                """,
                [pictureID, SearchStretches.packed(periods), limit] + window.bindings
            ) { PictureAppearance(frame: Self.frameReference($0), box: FramePicture.unpacked($0.data(Self.frameColumnCount))) }
        }
        return appearances
    }

    // MARK: Sound

    /// The columns `soundRecord(_:)` reads, of `sound` joined with its `soundFile`.
    private static let soundColumns = "sound.id, sound.track, sound.bundleID, soundFile.relativePath, sound.trackIndex, sound.startDate, sound.endDate"
    private static let soundJoin = "sound JOIN soundFile ON soundFile.id = sound.fileID"

    private static func soundRecord(_ row: SQLiteRow) -> SoundRecord? {
        guard let track = SoundTrack(kind: row.text(1), bundleID: row.isNull(2) ? nil : row.text(2)) else { return nil }
        return SoundRecord(
            id: row.integer(0), track: track, relativePath: row.text(3), trackIndex: Int(row.integer(4)), startDate: row.date(5),
            endDate: row.isNull(6) ? nil : row.date(6)
        )
    }

    /// Stores the row of a track's sound file that is about to be written, committed and on
    /// the disk, and returns it with the place of its file.
    func beginSound(_ track: SoundTrack, at startDate: Date) throws -> SoundRecord {
        let sound = try change {
            try database.run("INSERT INTO soundFile (relativePath) VALUES ('')")
            let fileID = try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
            let relativePath = location.soundRelativePath(id: fileID, startDate: startDate)
            try database.run("UPDATE soundFile SET relativePath = ? WHERE id = ?", relativePath, fileID)
            try database.run(
                "INSERT INTO sound (fileID, track, bundleID, startDate, textState) VALUES (?, ?, ?, ?, ?)",
                fileID, track.kind, track.bundleID, startDate, (track == .played ? TextState.read : TextState.notRead).rawValue
            )
            let id = try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
            return SoundRecord(id: id, track: track, relativePath: relativePath, startDate: startDate)
        }
        makeRowOfNewFileDurable()
        if track != .played {
            soundReach?.open[sound.id] = startDate
            recordingChanged(from: startDate)
        }
        return sound
    }

    /// Notes that a sound file is complete on disk. The sound ends no earlier than what was
    /// said in it: the speech is kept also when the file holds less than was transcribed.
    func endSound(id: Int64, at endDate: Date, byteCount: Int64) throws {
        let endDate = try change {
            let end = max(endDate, try lastSpeech(inSound: id) ?? endDate)
            try database.run("UPDATE sound SET endDate = MAX(?, startDate) WHERE id = ?", end, id)
            try database.run("UPDATE soundFile SET byteCount = ? WHERE id = (SELECT fileID FROM sound WHERE id = ?)", byteCount, id)
            return end
        }
        if var reach = soundReach, let start = reach.open.removeValue(forKey: id) {
            reach.length = max(reach.length, endDate.timeIntervalSince(start))
            soundReach = reach
        }
        recordingChanged(from: endDate)
    }

    /// The end of the last sentence transcribed from a sound.
    private func lastSpeech(inSound id: Int64) throws -> Date? {
        try database.query("SELECT MAX(endDate) FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') = ?", [id]) {
            $0.isNull(0) ? nil : $0.date(0)
        }.first ?? nil
    }

    /// Whether the sound still waits for its end. The end can come after a deletion, when
    /// another sound can have the identifier: its file has another path.
    private func isUnended(_ sound: SoundRecord) throws -> Bool {
        try !database.query(
            "SELECT 1 FROM \(Self.soundJoin) WHERE sound.id = ? AND soundFile.relativePath = ? AND sound.endDate IS NULL",
            [sound.id, sound.relativePath], map: { _ in true }
        ).isEmpty
    }

    /// Ends a sound whose file is no longer written, when it still waits for that.
    func end(_ sound: SoundRecord, holding content: SoundContent) throws {
        switch content {
        case .sound(let duration, let byteCount): try endSound(sound, at: sound.startDate.addingTimeInterval(duration), byteCount: byteCount)
        case .nothing: try endEmptySound(sound)
        }
    }

    /// Notes that the file of a sound is complete on disk, when the sound still waits for it.
    private func endSound(_ sound: SoundRecord, at endDate: Date, byteCount: Int64) throws {
        guard try isUnended(sound) else { return }
        try endSound(id: sound.id, at: endDate, byteCount: byteCount)
    }

    /// Ends a sound whose file is gone or holds no sound: it is deleted, unless something said
    /// in it was transcribed. Then that is kept, and the sound ends with it.
    func endEmptySound(_ sound: SoundRecord) throws {
        try change {
            guard try isUnended(sound) else { return }
            if try lastSpeech(inSound: sound.id) != nil { return try endSound(id: sound.id, at: sound.startDate, byteCount: 0) }
            try deleteSounds(ids: [sound.id])
            try deleteOrphanedRows()
        }
        removeJustListed()
    }

    /// Deletes sounds with their speech, and lists their files to remove once no other sound
    /// is in them (`fileToRemove`). Runs inside a change.
    private func deleteSounds(ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        soundReach = nil
        recordingChanged()
        let identifiers = Self.jsonArray(ids)
        let files = try database.query(
            """
            SELECT DISTINCT soundFile.id, soundFile.relativePath
            FROM json_each(?) AS asked JOIN sound ON sound.id = asked.value JOIN soundFile ON soundFile.id = sound.fileID
            """,
            [identifiers]
        ) { ($0.integer(0), $0.text(1)) }
        try database.run(
            "DELETE FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') IN (SELECT value FROM json_each(?))", identifiers
        )
        // An empty sound is deleted in the course of recording, and nothing was given of it.
        if database.changedRowCount > 0 {
            permittedRows.recordsWereDeleted()
            try noteOrphanedRows()
        }
        try database.run("DELETE FROM sound WHERE id IN (SELECT value FROM json_each(?))", identifiers)
        for (fileID, relativePath) in files where try database.query("SELECT 1 FROM sound WHERE fileID = ?", [fileID], map: { _ in true }).isEmpty {
            try database.run("DELETE FROM soundFile WHERE id = ?", fileID)
            try noteRemoval(ofFileAt: location.pathInLibrary(ofSound: relativePath))
        }
    }

    /// The sounds that hold any moment from `start` to `end`, oldest first. A sound still
    /// being recorded has no end yet and holds every moment after its start.
    func sounds(from start: Date, to end: Date) throws -> [SoundRecord] {
        try database.query(
            """
            SELECT \(Self.soundColumns) FROM \(Self.soundJoin)
            WHERE sound.startDate < ? AND (sound.endDate IS NULL OR sound.endDate > ?) ORDER BY sound.startDate, sound.id
            """,
            [end, start], map: Self.soundRecord
        ).compactMap { $0 }
    }

    /// The stretches of recorded sound that touch the time from `start` to `end`, oldest
    /// first. A sound is transcribed from its start on, so one in work has two: what was
    /// transcribed, and what waits. What this app played is left out.
    func soundStretches(from start: Date, to end: Date) throws -> [SoundStretch] {
        try database.query(
            """
            SELECT sound.track, sound.bundleID, sound.startDate, sound.endDate, sound.textState, (SELECT MAX(end) FROM soundWindow WHERE soundID = sound.id)
            FROM soundTime AS held CROSS JOIN sound ON sound.id = held.id
            WHERE held.startDate <= ?2 AND held.endDate >= ?1 AND sound.track != 'played'
                AND sound.startDate <= ?2 AND (sound.endDate IS NULL OR sound.endDate > ?1)
            ORDER BY sound.startDate, sound.id
            """,
            [start, end]
        ) { row -> [SoundStretch] in
            guard let track = SoundTrack(kind: row.text(0), bundleID: row.text(1)) else { return [] }
            let first = row.date(2), last = row.isNull(3) ? nil : row.date(3)
            let state = TextState(rawValue: row.integer(4)) ?? .notRead
            let whole = SoundStretch(track: track, startDate: first, endDate: last, textState: state)
            guard state == .notRead, !row.isNull(5) else { return [whole] }
            let reached = first.addingTimeInterval(Double(row.integer(5)) / Double(SoundTrack.sampleRate))
            let done = SoundStretch(track: track, startDate: first, endDate: min(reached, last ?? .distantFuture), textState: .read)
            guard reached < last ?? .distantFuture else { return [done] }
            return [done, SoundStretch(track: track, startDate: reached, endDate: last, textState: .notRead)]
        }.flatMap(\.self).filter { $0.startDate <= end && $0.endDate ?? .distantFuture > start }
    }

    /// What was said, with its words, of spans of kind `speech`.
    func speech(of spans: [SpanRecord]) throws -> [MomentRecord.Speech] {
        try spans.compactMap { span in
            guard let value = try? JSONDecoder().decode(SpeechValue.self, from: Data(span.value.utf8)),
                  let text = try Self.reading(id: value.reading, in: database) else { return nil }
            return MomentRecord.Speech(span: span, track: span.identifier.flatMap { SoundTrack(kind: $0, bundleID: value.bundleID) }, text: text)
        }
    }

    /// The sounds whose files were being written when the app last stopped.
    func unendedSounds() throws -> [SoundRecord] {
        try database.query("SELECT \(Self.soundColumns) FROM \(Self.soundJoin) WHERE sound.endDate IS NULL ORDER BY sound.id", map: Self.soundRecord)
            .compactMap { $0 }
    }

    /// Leaves a sound of an earlier run to the recorder: it could not be ended at launch, or
    /// before a pass, after the failed `attempts` to measure its file.
    func leaveUnended(_ sound: SoundRecord, attempts: MeasuringAttempts = MeasuringAttempts()) {
        soundsLeftUnended.append(SoundLeftUnended(record: sound, attempts: attempts))
    }

    /// Leaves the sounds of earlier runs, begun before `launch`, to the recorder: they could
    /// not be read at launch. It reads them when it takes them.
    func leaveUnreadSoundsUnended(begunBefore launch: Date) {
        unreadSoundsBegunBefore = launch
    }

    /// The sounds of earlier runs that the recorder is to end. Those that could not be read at
    /// launch are read again, until that works.
    func takeSoundsLeftUnended() -> [SoundLeftUnended] {
        if let launch = unreadSoundsBegunBefore {
            do {
                let unread = try database.query(
                    "SELECT \(Self.soundColumns) FROM \(Self.soundJoin) WHERE sound.endDate IS NULL AND sound.startDate < ? ORDER BY sound.id", [launch], map: Self.soundRecord
                ).compactMap { $0 }
                unreadSoundsBegunBefore = nil
                soundsLeftUnended += unread.filter { sound in !soundsLeftUnended.contains { $0.record.id == sound.id } }
                    .map { SoundLeftUnended(record: $0, attempts: MeasuringAttempts()) }
            } catch {
                logger.error("Could not read the sounds of earlier runs: \(String(describing: error))")
            }
        }
        defer { soundsLeftUnended = [] }
        return soundsLeftUnended
    }

    /// The oldest sounds not yet transcribed to their end, whether complete or still being
    /// recorded, from the one after `after` on: those of what the Mac played first, since
    /// the microphones' are transcribed after what was played over their time
    /// (`isPlayedSpeechSettled`).
    func soundsAwaitingText(since date: Date? = nil, after: (isMicrophone: Bool, id: Int64) = (false, 0), limit: Int) throws -> [SoundRecord] {
        try database.query(
            """
            SELECT \(Self.soundColumns) FROM \(Self.soundJoin)
            WHERE sound.textState = 0 AND ((sound.track = 'microphone') > ?1 OR ((sound.track = 'microphone') = ?1 AND sound.id > ?2))
                AND (?4 IS NULL OR sound.endDate IS NULL OR sound.endDate >= ?4)
            ORDER BY sound.track = 'microphone', sound.id LIMIT ?3
            """,
            [after.isMicrophone, after.id, limit, date], map: Self.soundRecord
        ).compactMap { $0 }
    }

    /// The sound `id`, when it waits to be transcribed.
    func soundAwaitingText(id: Int64) throws -> SoundRecord? {
        try database.query(
            "SELECT \(Self.soundColumns) FROM \(Self.soundJoin) WHERE sound.textState = 0 AND sound.id = ?", [id], map: Self.soundRecord
        ).first ?? nil
    }

    /// Where a sound has been transcribed to, in samples from its start: the end of its last window.
    func transcribedEnd(ofSound soundID: Int64) throws -> Int {
        try database.query("SELECT MAX(end) FROM soundWindow WHERE soundID = ?", [soundID]) { $0.isNull(0) ? 0 : Int($0.integer(0)) }.first ?? 0
    }

    /// Whether what the Mac played from `start` to `end` is transcribed: every sound of what
    /// was played that holds a moment of it is transcribed to its end, or past `end`. Before
    /// a window of the microphones is transcribed, the words played over its time must be
    /// known (`EchoInTranscript`).
    func isPlayedSpeechSettled(from start: Date, to end: Date) throws -> Bool {
        try database.query(
            """
            SELECT 1 FROM sound
            WHERE sound.track != 'microphone' AND sound.textState = 0 AND sound.startDate < ?2 AND (sound.endDate IS NULL OR sound.endDate > ?1)
                AND COALESCE((SELECT MAX(end) FROM soundWindow WHERE soundID = sound.id), 0) < (?2 - sound.startDate) * ?3
            LIMIT 1
            """,
            [start, end, SoundTrack.sampleRate]
        ) { _ in true }.isEmpty
    }

    /// Makes the stored speech that which `provenance` writes: every sound waits to be
    /// transcribed again from its start. What was transcribed before stays until the window
    /// it was said in is transcribed again.
    func prepareSpeech(for provenance: Provenance) throws {
        let name = provenance.description
        let current = try database.query("SELECT value FROM property WHERE name = 'speechProvenance'") { $0.text(0) }.first
        guard current != name else { return }
        try change {
            try database.run("DELETE FROM soundWindow")
            try database.run("UPDATE sound SET textState = ? WHERE track != 'played' AND textState != ?", TextState.notRead.rawValue, TextState.notRead.rawValue)
            try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('speechProvenance', ?)", name)
        }
    }

    /// Stores what was said in one window of a sound, each stretch as a span of the activity
    /// log that names its reading and, for an app's sound, the app, and notes that the window
    /// was transcribed. Speech stored before for the sound and said within the window is
    /// replaced. Nothing is stored for a sound that was deleted meanwhile, nor speech that
    /// other files or code wrote than the library's speech is now from (`prepareSpeech`).
    /// Returns whether the speech was stored.
    /// Statements write the kind `speech` out, so that the index of speech by sound applies.
    @discardableResult
    func setSpeech(
        _ speech: [HeardSpeech], in window: Range<Int>, of sound: SoundRecord, deviceID: Int64, provenance: Provenance, source: String
    ) throws -> Bool {
        try change {
            guard try isCurrent(provenance, forSound: sound) else { return false }
            let rate = Double(SoundTrack.sampleRate)
            let start = sound.startDate.addingTimeInterval(Double(window.lowerBound) / rate)
            let end = sound.startDate.addingTimeInterval(Double(window.upperBound) / rate)
            let replaced = try database.query(
                "SELECT COUNT(*) FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') = ? AND startDate >= ? AND startDate < ?",
                [sound.id, start, end]
            ) { $0.integer(0) }.first ?? 0
            try database.run(
                "DELETE FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') = ? AND startDate >= ? AND startDate < ?",
                sound.id, start, end
            )
            for heard in speech {
                let readingID = try Self.store(TextReading(speech: heard.text), in: database, hashes: hashes)
                try Self.makeEntries(ofReading: readingID, in: database)
                let value = SpeechValue(
                    reading: readingID, sound: sound.id, provenance: provenance.description, echoCanceller: heard.echoCanceller,
                    bundleID: sound.track.bundleID
                )
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    SpanRecord.speechKind, deviceID, heard.startDate, max(heard.endDate, heard.startDate), heard.resolution, sound.track.kind,
                    StateReading.encoded(value), source, UUID.timeOrdered()
                )
            }
            try database.run(
                "INSERT OR REPLACE INTO soundWindow (soundID, start, end) VALUES (?, ?, ?)", sound.id, window.lowerBound, window.upperBound
            )
            if replaced > 0 { try deleteOrphanedRows() }
            return true
        }
    }

    /// The text of the sentences that the Mac was heard playing, on every track of what was
    /// played, that overlap `start` to `end`, in order.
    func playedSpeech(from start: Date, to end: Date) throws -> [String] {
        let readings = try database.query(
            """
            SELECT json_extract(span.value, '$.reading') FROM spanTime CROSS JOIN span ON span.id = spanTime.id
            WHERE spanTime.startDate <= ?1 AND spanTime.endDate >= ?2
                AND span.kind = 'speech' AND span.identifier != 'microphone'
                AND span.startDate < ?1 AND span.endDate > ?2
            ORDER BY span.startDate, span.id
            """,
            [end, start]
        ) { $0.integer(0) }
        return try readings.compactMap { try Self.reading(id: $0, in: database)?.text(of: .speech) }
    }

    /// Both an unreadable file and a finished transcript belong to the file that was
    /// read. Its row identifier alone can name a newer recording after deletion.
    @discardableResult
    func setTextState(_ state: TextState, forSound sound: SoundRecord, provenance: Provenance) throws -> Bool {
        try change {
            guard try isCurrent(provenance, forSound: sound) else { return false }
            try database.run("UPDATE sound SET textState = ? WHERE id = ?", state.rawValue, sound.id)
            return true
        }
    }

    private func isCurrent(_ provenance: Provenance, forSound sound: SoundRecord) throws -> Bool {
        try !database.query(
            "SELECT 1 FROM \(Self.soundJoin) WHERE sound.id = ? AND soundFile.relativePath = ? AND (SELECT value FROM property WHERE name = 'speechProvenance') = ?",
            [sound.id, sound.relativePath, provenance.description], map: { _ in true }
        ).isEmpty
    }

    // MARK: Activity log

    /// The row of a Mac the app records on, made on first use. It is known by the identifier
    /// of its hardware; its name is a value that changes and is recorded in spans.
    func deviceID(identifier: String, model: String) throws -> Int64 {
        if let id = try database.query("SELECT id FROM device WHERE identifier = ?", [identifier], map: { $0.integer(0) }).first { return id }
        return try change {
            try database.run("INSERT INTO device (identifier, model) VALUES (?, ?)", identifier, model)
            return try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
        }
    }

    /// Ordinary observations share the recorder's transaction. A recording rule and
    /// its cuts to imported states commit together before a pass may use them.
    /// - Parameter wasLost: Whether the changes were lost once. They are committed when this
    ///   returns: with more and more after them they would be lost again for as long as nothing
    ///   can be saved.
    func recordActivity(
        _ transition: ActivityRecorder.Transition, deviceID: Int64, open: [StateReading: Int64], after previous: ActivityCommit?, wasLost: Bool = false
    ) throws -> (ids: [StateReading: Int64], commit: ActivityCommit?) {
        // Another writer could lose the transaction between preparing this change and
        // reaching the library. The next attempt starts with the lost changes.
        guard previous?.outcome != .rolledBack else { throw ActivityWriteLost() }
        let immediate = wasLost || transition.reconcileImports || transition.checkpoint != nil
        // The nested calls report the dates of the spans they change. Import
        // boundaries and the separation of plays can also change older spans.
        let changesPast = transition.reconcileImports || transition.ends.contains { $0.reading.kind == SpanRecord.nowPlayingKind }
        let ids = try change(commit: immediate ? .atOnce : .gathered, scope: changesPast ? .any : .none) {
            var ids = open
            for (reading, date, resolution) in transition.ends {
                if let id = ids.removeValue(forKey: reading) {
                    try endSpan(id: id, at: date, resolution: resolution)
                    if reading.kind == SpanRecord.nowPlayingKind {
                        try Self.separatePlays(of: deviceID, changed: [id], in: database)
                    }
                }
            }
            for (reading, span, precedesRun) in transition.starts {
                ids[reading] = try (precedesRun ? continueSpan(as: span) : nil)
                    ?? insert(precedesRun ? afterEarlierRuns(span) : span, text: reading.text, artwork: reading.artwork)
            }
            if transition.reconcileImports { try applyImportBoundary(deviceID: deviceID) }
            if let checkpoint = transition.checkpoint { try setActivityCheckpoint(checkpoint) }
            return ids
        }
        return (ids, immediate ? nil : gathered)
    }

    struct ActivityWriteLost: Error {}

    /// A source works out an onset from the time that has passed since, so two reads of one
    /// onset differ by milliseconds.
    private static let onsetPrecision: TimeInterval = 1

    /// The last of the spans in which earlier runs of the log recorded the thing `span` is
    /// about, if it reaches past the start of `span`.
    private func earlierRunsSpan(of span: SpanRecord) throws -> SpanRecord? {
        try spans(from: span.startDate, to: .distantFuture, kinds: [span.kind])
            .filter { $0.deviceID == span.deviceID && $0.source == span.source && $0.identifier == span.identifier }
            .max { ($0.endDate ?? .distantFuture) < ($1.endDate ?? .distantFuture) }
    }

    /// A state that has held since before this run, and that an earlier run recorded from the
    /// same onset or a later one, never ended: the earlier run's span goes on. Returns `nil`
    /// when there is no such span.
    private func continueSpan(as span: SpanRecord) throws -> Int64? {
        guard let earlier = try earlierRunsSpan(of: span), let end = earlier.endDate, earlier.value == span.value,
              span.startDate < earlier.startDate.addingTimeInterval(Self.onsetPrecision) else { return nil }
        try change(commit: .gathered, scope: .from(end)) {
            recordingChanged(from: end)
            try database.run("UPDATE span SET endDate = NULL WHERE id = ?", earlier.id)
        }
        return earlier.id
    }

    /// An earlier run sees the end of a state some seconds after it. What began in those
    /// seconds begins at the end that was stored.
    private func afterEarlierRuns(_ span: SpanRecord) throws -> SpanRecord {
        var span = span
        if let end = try earlierRunsSpan(of: span)?.endDate { span.startDate = max(span.startDate, end) }
        return span
    }

    /// Stores a span and returns its identifier. A span that still holds has no end date.
    /// - Parameter text: The text the span holds, for a span of the text of a window. It is
    ///   stored as a reading in the document of the window of the span's app that was in
    ///   front when the span began, with its entries, and the span's value names it.
    /// - Parameter artwork: For a span of what played, the item's picture, which the library
    ///   keeps once and the span's value names.
    @discardableResult
    func insert(_ span: SpanRecord, text: TextReading? = nil, artwork: Artwork? = nil) throws -> Int64 {
        try change(commit: .gathered, scope: .from(span.startDate)) {
            recordingChanged(from: span.startDate)
            var value = span.value
            if span.kind == SpanRecord.windowKind {
                // A window's description is text like any other: it is stored as a reading,
                // which the span names, and is an entry by itself, so that search finds the
                // window by it.
                value = try Self.describing(span.value, in: database, hashes: hashes)
                try database.run(
                    "INSERT OR IGNORE INTO entry (descriptionID) SELECT json_extract(?1, '$.reading') WHERE json_extract(?1, '$.reading') IS NOT NULL",
                    value
                )
            } else if span.kind == SpanRecord.nowPlayingKind {
                value = try Self.describingPlay(span.value, artwork: artwork, in: database, hashes: hashes)
            } else if let text, var content = try? JSONDecoder().decode(WindowContentValue.self, from: Data(span.value.utf8)) {
                let description = try database.query(
                    "SELECT \(Self.frontWindowDescription(ofApp: "?1", at: "?2"))", [content.bundleID, span.startDate],
                    map: { $0.optionalInteger(0) }
                ).first ?? nil
                let readingID = try Self.store(text, under: description, in: database, hashes: hashes)
                try Self.makeEntries(ofReading: readingID, in: database)
                content.reading = readingID
                value = StateReading.encoded(content)
            }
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
        try change(commit: .gathered, scope: .from(date)) {
            recordingChanged(from: date)
            try database.run(
                "UPDATE span SET endDate = MAX(?, startDate), resolution = MAX(resolution, ?) WHERE id = ? AND endDate IS NULL",
                date, resolution, id
            )
        }
    }

    /// Stores events that belong together: all of them, or none.
    func insert(_ events: [EventRecord]) throws {
        try change(commit: .gathered, scope: .none) {
            for event in events {
                recordingChanged(from: event.date)
                try database.run(
                    "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, ?, ?)",
                    event.kind, event.deviceID, event.date, event.identifier, event.value, event.source
                )
            }
        }
    }

    func insert(_ event: EventRecord) throws {
        try change(commit: .gathered, scope: .none) {
            recordingChanged(from: event.date)
            try database.run(
                "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, ?, ?)",
                event.kind, event.deviceID, event.date, event.identifier, event.value, event.source
            )
        }
    }

    /// Notes that the activity log was writing at `checkpoint`, for `resumeActivity` to
    /// find after a launch.
    func setActivityCheckpoint(_ checkpoint: ActivityCheckpoint) throws {
        try change(commit: .gathered, scope: .none) {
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

    /// Puts the log in order when the app starts writing it again at `date`. The run before
    /// ended at the latest of its last checkpoint and the last thing it wrote: a frame it
    /// captured, an event or the start of a span the log wrote (under `source` or
    /// `otherSources`) after that checkpoint shows that it still ran then. Its spans left open are ended there, and the
    /// stretch from there to `date` is stored as one during which the log was not available,
    /// so that it does not read as a stretch where nothing happened: `paused` when recording
    /// was paused when the app stopped and is paused now (`isPaused`), since the setting does
    /// not change while the app does not run, else `notRunning`, with the app that keeps the
    /// log (`application`).
    ///
    /// The run ended within the checkpoint's resolution after it, so what it wrote later
    /// narrows that: the end keeps the part of it that is left.
    /// - Parameter otherSources: The other sources the log writes rows under (the ways what
    ///   plays is read, which name the spans of what played).
    func resumeActivity(
        at date: Date, deviceID: Int64, isPaused: Bool, turnedOff: Set<RecordingSwitch> = [], source: String, otherSources: [String] = [],
        excludedApps: ExcludedApps = .none, application: ApplicationIdentity
    ) throws {
        try change {
            recordingChanged()
            let checkpoint = try activityCheckpoint()
            // The first source read can suspend or fail after this run has opened spans.
            try setActivityCheckpoint(ActivityCheckpoint(date: date, resolution: ActivityRecorder.checkpointInterval))
            // A switch still off at launch also covers reports dated while the app did not
            // run. A quit closed its span at the checkpoint it wrote then, of no resolution;
            // a span ended at a checkpoint of the run's ended with the switch.
            for setting in turnedOff.intersection(RecordingSwitch.imported) {
                try database.run(
                    Self.resumeSwitchQuery,
                    date, deviceID, source, setting.logIdentifier, checkpoint?.date, checkpoint?.resolution
                )
            }
            if !excludedApps.identifiers.isEmpty {
                try database.run(
                    Self.resumeExclusionsQuery, date, deviceID, source, StateReading.encoded(excludedApps.identifiers),
                    checkpoint?.date, checkpoint?.resolution
                )
            }
            let sources = [source] + otherSources
            // Earlier runs could commit spans before the first checkpoint. The last
            // observed moment still closes all those spans, even without a checkpoint.
            let end = try lastWritten(after: checkpoint?.date ?? .distantPast, before: date, deviceID: deviceID, sources: sources)
            let resolution = checkpoint.map { max($0.date.addingTimeInterval($0.resolution).timeIntervalSince(end), 0) } ?? 0
            // A pause held at the end when its span was still open or ended there.
            let wasPaused = try !database.query(
                """
                SELECT 1 FROM span INDEXED BY span_logUnavailable
                WHERE kind = '\(SpanRecord.unavailableKind)' AND identifier = '\(ActivityRecorder.logIdentifier)' AND deviceID = ?
                    AND source = ? AND json_extract(value, '$.reason') = ? AND startDate <= ?4 AND (endDate IS NULL OR endDate >= ?4)
                """,
                [deviceID, source, ActivityRecorder.pausedReason, end], map: { _ in true }
            ).isEmpty
            let ended = try database.query(
                """
                UPDATE span SET endDate = MAX(CASE WHEN kind = '\(SpanRecord.windowKind)' THEN ?5 ELSE ?1 END, startDate), resolution = MAX(resolution, ?2)
                WHERE endDate IS NULL AND deviceID = ?3 AND source IN (SELECT value FROM json_each(?4))
                RETURNING kind, id
                """,
                // A span ends just outside the moments it names, and the last picture can be
                // of the very moment the run was last heard of. It shows the windows that were
                // open then, so they end at the first moment after it: a window behind the one
                // in front stays known as on that picture.
                [end, resolution, deviceID, StateReading.encoded(sources), Self.firstMoment(after: end)]
            ) { ($0.text(0), $0.integer(1)) }
            let plays = ended.compactMap { $0.0 == SpanRecord.nowPlayingKind ? $0.1 : nil }
            try Self.separatePlays(of: deviceID, changed: plays, in: database)
            guard checkpoint != nil, date > end else { return }
            let value = wasPaused && isPaused
                ? StateReading.encoded(["reason": ActivityRecorder.pausedReason])
                : StateReading.encoded(ActivityRecorder.NotRunningValue(application: application))
            try database.run(
                """
                INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                SpanRecord.unavailableKind, deviceID, end, date, resolution, ActivityRecorder.logIdentifier, value, source,
                UUID.timeOrdered()
            )
            if wasPaused && isPaused, let pause = try recordingPauses(deviceID: deviceID).ended.last {
                try recoverImportedPause(pause)
            }
        }
        spansLeftOpen = false
    }

    /// The last moment after `checkpoint` and before `date` at which the log on a device
    /// (under any of `sources`), or screen capture, wrote something; `checkpoint` when they
    /// wrote nothing then.
    private func lastWritten(after checkpoint: Date, before date: Date, deviceID: Int64, sources: [String]) throws -> Date {
        try database.query(
            "SELECT \(Self.lastWritten(after: "?1", before: "?2", deviceID: "?3", sources: "(SELECT value FROM json_each(?4))"))",
            [checkpoint, date, deviceID, StateReading.encoded(sources)], map: { $0.date(0) }
        ).first ?? checkpoint
    }

    /// The SQL expression of `lastWritten(after:before:deviceID:sources:)`, of the expressions
    /// given, for a statement and for the migration that put the stored log in order by it.
    /// - Parameter run: For a run whose next run had already written when this is asked: the
    ///   stretch stored at the next run's start (`id`), and when the next run may have begun
    ///   (`horizon`). A span stored before the stretch, and a frame of a window stored before
    ///   it, are the run's; a frame without a window and an event are the run's only before
    ///   the horizon.
    private static func lastWritten(
        after checkpoint: String, before date: String, deviceID: String, sources: String, run: (id: String, horizon: String)? = nil
    ) -> String {
        let frameOwner = run.map { "AND (windowSpanID < \($0.id) OR (windowSpanID IS NULL AND date < \($0.horizon)))" } ?? ""
        let eventOwner = run.map { "AND date < \($0.horizon)" } ?? ""
        let spanOwner = run.map { "AND id < \($0.id)" } ?? ""
        return """
        (SELECT COALESCE(MAX(written), \(checkpoint)) FROM (
            SELECT MAX(date) AS written FROM frame WHERE date > \(checkpoint) AND date < \(date) \(frameOwner)
            UNION ALL SELECT MAX(date) FROM event
            WHERE date > \(checkpoint) AND date < \(date) AND deviceID = \(deviceID) AND source IN \(sources) \(eventOwner)
            UNION ALL SELECT MAX(startDate) FROM span
            WHERE startDate > \(checkpoint) AND startDate < \(date) AND deviceID = \(deviceID) AND source IN \(sources) \(spanOwner)
        ))
        """
    }

    /// Every source the log writes rows under, as an SQL list, for the migrations.
    private static let writtenSources = sqlList(ActivityRecorder.writtenSources)

    /// The sources of the spans of what played (`NowPlayingSource.Method`), as an SQL list.
    private static let nowPlayingSources = sqlList(NowPlayingSource.Method.allCases.map(\.rawValue))

    private static func sqlList(_ values: [String]) -> String {
        "(" + values.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ", ") + ")"
    }

    /// The spans that held at any time within a range, in order of their start.
    /// - Parameter kinds: The kinds wanted; `nil` for all.
    func spans(from start: Date, to end: Date, kinds: Set<String>? = nil) throws -> [SpanRecord] {
        try spans(from: start, to: end, kinds: kinds, includingFrontWindows: false)
    }

    private func spans(from start: Date, to end: Date, kinds: Set<String>?, includingFrontWindows: Bool) throws -> [SpanRecord] {
        let windows = includingFrontWindows ? " OR (\(Self.isFrontWindow))" : ""
        // The kinds travel as one JSON array, so the statement is the same whatever their number.
        let kindList = kinds.map { StateReading.encoded($0.sorted()) }
        // The tree first (`CROSS JOIN` keeps the order): left to itself, SQLite reads every
        // span that began before the end by the index of starts.
        return try database.query(
            """
            SELECT \(Self.spanColumns(of: "span")) FROM spanTime CROSS JOIN span ON span.id = spanTime.id
            WHERE spanTime.startDate <= ?1 AND spanTime.endDate >= ?2
                AND span.startDate <= ?1 AND (span.endDate IS NULL OR span.endDate > ?2)
                AND span.kind != '\(SpanRecord.exclusionKind)'
                AND (?3 IS NULL OR span.kind IN (SELECT value FROM json_each(?3))\(windows))
            ORDER BY span.startDate, span.id
            """,
            [end, start, kindList], map: Self.spanRecord
        )
    }

    /// The span a UUID names; `nil` when it is not in the library (any more).
    func span(uuid: UUID) throws -> SpanRecord? {
        try database.query(
            "SELECT \(Self.spanColumns) FROM span WHERE uuid = ? AND kind != ?", [uuid, SpanRecord.exclusionKind], map: Self.spanRecord
        ).first
    }

    // MARK: Import

    /// The kinds of state read from an outside source, each with an index of its spans by device.
    private static let importedStateKinds: Set<String> = [SpanRecord.appFocusKind, SpanRecord.nowPlayingKind, SpanRecord.focusKind]

    func devices() throws -> [DeviceRecord] {
        var aliases: [Int64: [DeviceRecord.Alias]] = [:]
        let rows = try database.query(
            "SELECT deviceID, syncIdentifier, platform, systemBuild, lastSyncDate FROM deviceAlias ORDER BY lastSyncDate, syncIdentifier"
        ) { row in
            (row.integer(0), DeviceRecord.Alias(
                syncIdentifier: row.text(1), platform: row.optionalText(2), systemBuild: row.optionalText(3),
                lastSyncDate: row.isNull(4) ? nil : row.date(4)
            ))
        }
        for (deviceID, alias) in rows { aliases[deviceID, default: []].append(alias) }
        return try database.query("SELECT id, identifier, messagingIdentifier, model, label FROM device ORDER BY id") { row in
            DeviceRecord(
                id: row.integer(0), identifier: row.optionalText(1), messagingIdentifier: row.optionalText(2), model: row.optionalText(3),
                label: row.optionalText(4), aliases: aliases[row.integer(0)] ?? []
            )
        }
    }

    /// The row of the device that the system's sync names by `syncIdentifier`, made on first
    /// use for a device the sync's list does not hold.
    func deviceID(syncIdentifier: String, platform: String?, systemBuild: String?, revision: Int? = nil) throws -> Int64 {
        if let id = try aliasDeviceID(syncIdentifier) { return id }
        return try change(importing: revision) {
            try database.run("INSERT INTO device DEFAULT VALUES")
            let id = try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
            try database.run(
                "INSERT INTO deviceAlias (syncIdentifier, deviceID, platform, systemBuild) VALUES (?, ?, ?, ?)", syncIdentifier, id, platform, systemBuild
            )
            return id
        }
    }

    private func aliasDeviceID(_ syncIdentifier: String) throws -> Int64? {
        try database.query("SELECT deviceID FROM deviceAlias WHERE syncIdentifier = ?", [syncIdentifier]) { $0.integer(0) }.first
    }

    /// Stores what the system's sync says now of the devices: each of its identifiers is an
    /// alias of one device, the one the system's messaging identifier names when it gives one,
    /// and this Mac's own is an alias of the row `thisDeviceID`. Two rows that turn out to be
    /// one device by those identifiers become one, with all that was recorded of either.
    /// The pass goes on from the numbers of the devices, so what differs is committed when
    /// this returns. Most passes find nothing that differs.
    func noteSyncPeers(_ peers: [BiomeStore.Peer], thisDeviceID: Int64, revision: Int) throws {
        let known = try devices()
        let aliases = Dictionary(known.flatMap { device in device.aliases.map { ($0.syncIdentifier, (device: device, alias: $0)) } }) { first, _ in first }
        func alias(of peer: BiomeStore.Peer) -> DeviceRecord.Alias {
            DeviceRecord.Alias(
                syncIdentifier: peer.identifier, platform: peer.platform, systemBuild: peer.systemBuild, lastSyncDate: peer.lastSyncDate
            )
        }
        func device(of peer: BiomeStore.Peer) throws -> Int64? {
            if peer.isThisDevice { return thisDeviceID }
            if let messaging = peer.messagingIdentifier,
               let id = try database.query("SELECT id FROM device WHERE messagingIdentifier = ?", [messaging], map: { $0.integer(0) }).first {
                return id
            }
            return aliases[peer.identifier]?.device.id
        }
        let differs = try peers.contains { peer in
            guard let current = aliases[peer.identifier] else { return true }
            let isNamed = peer.isThisDevice || peer.messagingIdentifier == nil || current.device.messagingIdentifier != nil
            return try !isNamed || current.alias != alias(of: peer) || current.device.id != device(of: peer)
        }
        guard differs else { return }
        try change(importing: revision) {
            for peer in peers {
                let current = aliases[peer.identifier], alias = alias(of: peer)
                let target: Int64
                if let known = try device(of: peer) {
                    target = known
                } else {
                    try database.run("INSERT INTO device DEFAULT VALUES")
                    target = try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
                }
                if !peer.isThisDevice, let messaging = peer.messagingIdentifier {
                    try database.run("UPDATE device SET messagingIdentifier = ? WHERE id = ? AND messagingIdentifier IS NULL", messaging, target)
                }
                if let current, current.device.id != target, current.device.identifier == nil {
                    try mergeDevice(current.device.id, into: target)
                }
                guard current?.device.id != target || current?.alias != alias else { continue }
                try database.run(
                    """
                    INSERT INTO deviceAlias (syncIdentifier, deviceID, platform, systemBuild, lastSyncDate) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (syncIdentifier) DO UPDATE SET
                        deviceID = excluded.deviceID, platform = excluded.platform, systemBuild = excluded.systemBuild,
                        lastSyncDate = excluded.lastSyncDate
                    """,
                    peer.identifier, target, peer.platform, peer.systemBuild, peer.lastSyncDate
                )
            }
        }
    }

    /// Moves all that was recorded of one device's row to another's, which is the same device.
    private func mergeDevice(_ source: Int64, into target: Int64) throws {
        for table in ["span", "event", "importSegment", "deviceAlias"] {
            try database.run("UPDATE \(table) SET deviceID = ? WHERE deviceID = ?", target, source)
        }
        try database.run(
            "UPDATE device SET label = (SELECT label FROM device WHERE id = ?1) WHERE id = ?2 AND label IS NULL", source, target
        )
        try database.run("DELETE FROM device WHERE id = ?", source)
    }

    /// Sets the name the user gives a device; `nil` or an empty name takes it away.
    func setLabel(_ label: String?, forDevice id: Int64) throws {
        try change {
            try database.run("UPDATE device SET label = NULLIF(?, '') WHERE id = ?", label, id)
            guard database.changedRowCount == 1 else { throw DeviceNotFound() }
        }
    }

    struct DeviceNotFound: Error {}

    /// The devices whose activity the system reported, each with the first and last moment of
    /// what is kept of it and the apps most often in front on it, most often first.
    func reportedDevices() throws -> [ReportedDevice] {
        let extents = try database.query(
            """
            SELECT segment.deviceID, MIN(first), MAX(last), SUM(records)
            FROM importSegment AS segment JOIN (
                SELECT segmentID, COUNT(DISTINCT offset) AS records, MIN(COALESCE(span.startDate, event.date)) AS first,
                       MAX(COALESCE(span.endDate, span.startDate, event.date)) AS last
                FROM importOrigin AS origin LEFT JOIN span ON span.id = origin.spanID LEFT JOIN event ON event.id = origin.eventID
                GROUP BY segmentID
            ) AS report ON report.segmentID = segment.id
            GROUP BY segment.deviceID
            """
        ) { ($0.integer(0), $0.date(1), $0.date(2), Int($0.integer(3))) }
        let known = try devices()
        return try extents.compactMap { deviceID, first, last, count in
            guard let device = known.first(where: { $0.id == deviceID }) else { return nil }
            let applications = try database.query(
                """
                SELECT identifier FROM span WHERE kind = 'appFocus' AND deviceID = ?1 AND json_extract(value, '$.focusType') = 'App'
                GROUP BY identifier ORDER BY COUNT(*) DESC, identifier LIMIT 3
                """,
                [deviceID]
            ) { $0.text(0) }
            return ReportedDevice(device: device, interval: DateInterval(start: first, end: max(first, last)), recordCount: count, applications: applications)
        }
    }

    /// How many records of each file of a source were read, by the file's folder and name.
    func importedRecordCounts(source: String) throws -> [String: [String: Int]] {
        var counts: [String: [String: Int]] = [:]
        for (folder, name, count) in try database.query(
            "SELECT folder, name, recordCount FROM importSegment WHERE source = ?", [source], map: { ($0.text(0), $0.text(1), Int($0.integer(2))) }
        ) {
            counts[folder, default: [:]][name] = count
        }
        return counts
    }

    /// The stretches of time whose recordings the user deleted, by deleting everything or by
    /// keeping recordings only for a time. What an outside source reports later of a moment in
    /// one of them is not stored, so that what was deleted does not come back.
    func deletedPeriods() throws -> [DateInterval] {
        try database.query("SELECT startDate, endDate FROM deletedPeriod ORDER BY startDate") {
            DateInterval(start: $0.date(0), end: max($0.date(0), $0.date(1)))
        }
    }

    /// Notes a stretch that was deleted, as one with the stretches it meets.
    private func noteDeleted(from start: Date, to end: Date) throws {
        importRevision.invalidate()
        let met = try database.query(
            "DELETE FROM deletedPeriod WHERE startDate <= ?2 AND endDate >= ?1 RETURNING startDate, endDate", [start, end]
        ) { ($0.date(0), $0.date(1)) }
        try database.run(
            "INSERT INTO deletedPeriod (startDate, endDate) VALUES (?, ?)",
            met.map(\.0).reduce(start, min), met.map(\.1).reduce(end, max)
        )
    }

    private static let importBoundary = """
        kind = '\(SpanRecord.exclusionKind)' OR (
            kind = '\(SpanRecord.unavailableKind)' AND identifier IN ('\(RecordingSwitch.reportedActivity.logIdentifier)', '\(NowPlayingSource.identifier)')
            AND json_extract(value, '$.reason') = '\(RecordingSwitch.turnedOffReason)'
        )
        """

    static let importBoundaryQuery = """
        SELECT identifier, startDate, endDate, kind FROM span
        WHERE deviceID = ? AND (\(importBoundary)) ORDER BY startDate
        """

    // Keep the recording rules in the predicate so SQLite can use their partial index.
    static let resumeSwitchQuery = """
        UPDATE span SET endDate = MAX(startDate, ?)
        WHERE deviceID = ? AND source = ? AND (\(importBoundary))
            AND kind = '\(SpanRecord.unavailableKind)' AND identifier = ?
            AND (endDate IS NULL OR (endDate = ? AND ? = 0))
        """

    static let resumeExclusionsQuery = """
        UPDATE span SET endDate = MAX(startDate, ?)
        WHERE deviceID = ? AND source = ? AND kind = '\(SpanRecord.exclusionKind)'
            AND identifier IN (SELECT value FROM json_each(?))
            AND (endDate IS NULL OR (endDate = ? AND ? = 0))
        """

    /// The system can append an older record to another file long after the source
    /// is turned back on. Only recording rules on the Mac that runs the import apply.
    func importBoundaries(deviceID: Int64, through now: Date) throws -> ImportBoundaries {
        let reports = RecordingSwitch.reportedActivity.logIdentifier
        let spans = try database.query(
            Self.importBoundaryQuery, [deviceID]
        ) { (identifier: $0.text(0), start: $0.date(1), end: $0.isNull(2) ? nil : $0.date(2) as Date?, kind: $0.text(3)) }
        var boundaries = ImportBoundaries(observedAt: now)
        for span in spans {
            let exclusion = span.kind == SpanRecord.exclusionKind
            let end = span.end ?? (exclusion ? .distantFuture : now)
            guard end > span.start else { continue }
            let interval = DateInterval(start: span.start, end: end)
            if exclusion {
                boundaries.append(interval, excluding: span.identifier)
            } else {
                boundaries.append(interval, forAllDevices: span.identifier == reports)
            }
        }
        return boundaries
    }

    /// Stores what a run of records of one file says, and that the file is read up to the
    /// end of the run: all of it, or nothing.
    ///
    /// A state that begins ends the states of its kind that the device still has open, and a
    /// record that is met again changes nothing: the state it begins is open with its value, the
    /// state it ends has ended, and what it shares has its row.
    func store(_ batch: ImportBatch, revision: Int, beforeCommit: @Sendable () -> Void = {}) throws -> ImportBatch.Outcome {
        try importRevision.check(revision)
        return try change(importing: revision) {
            recordingChanged()
            try database.run(
                """
                INSERT INTO importSegment (source, folder, name, deviceID, recordCount) VALUES (?, ?, ?, ?, 0)
                ON CONFLICT (source, folder, name) DO NOTHING
                """,
                batch.source, batch.folder, batch.segment, batch.deviceID
            )
            let segmentID = try database.query(
                "SELECT id FROM importSegment WHERE source = ? AND folder = ? AND name = ?", [batch.source, batch.folder, batch.segment]
            ) { $0.integer(0) }.first ?? 0
            var outcome = ImportBatch.Outcome()
            // The spans the batch made or changed, which a pause may cut.
            var touched: [Int64] = []
            var newPlays: [Int64: Int] = [:]
            for record in batch.records {
                guard try database.query(
                    "SELECT 1 FROM importOrigin WHERE segmentID = ? AND offset = ?", [segmentID, record.offset], map: { _ in true }
                ).isEmpty else { continue }
                var spanID: Int64?
                var eventID: Int64?
                var additionalPieces: ArraySlice<Int64> = []
                let date = record.fact.date
                // A late report can shorten a state cut by a recording rule.
                // A report from after the cut cannot extend it.
                let turnedOff = batch.turnedOff.first { $0.start > date }?.start
                let boundary = [turnedOff, record.excludedAt].compactMap { $0 }.min()
                switch record.fact.change {
                case .begin(let kind, let identifier, let value, let endsOthersExactly):
                    let states = try Self.importedStates(kind)
                    let value = kind == SpanRecord.nowPlayingKind ? try Self.describingPlay(value, artwork: nil, in: database, hashes: hashes) : value
                    if let previous = try previousState(kind, of: batch, at: date, boundary: boundary, refineEstimate: true) {
                        if previous.identifier == identifier, previous.value == value { continue }
                        try end(previous, at: date, exactly: endsOthersExactly)
                        touched.append(previous.id)
                    }
                    // A record that arrives after later ones holds until the next state began.
                    var next = try database.query(
                        "SELECT MIN(startDate) FROM span INDEXED BY span_\(kind) WHERE \(states) AND startDate > ?", [batch.deviceID, batch.source, date]
                    ) { $0.isNull(0) ? nil : $0.date(0) as Date? }.first ?? nil
                    if let boundary { next = min(next ?? boundary, boundary) }
                    let exact = endsOthersExactly || next == boundary
                    spanID = try insertImported(
                        kind: kind, batch: batch, start: date, end: next,
                        resolution: next.map { exact ? 0 : $0.timeIntervalSince(date) } ?? 0, identifier: identifier, value: value
                    )
                case .end(let kind, let identifier, let exactly):
                    guard let previous = try previousState(kind, of: batch, at: date, boundary: boundary, refineEstimate: exactly),
                          !exactly || identifier == nil || identifier == previous.identifier else { continue }
                    if exactly, let resumed = batch.turnedOff.last(where: { $0.end <= date })?.end, previous.start < resumed { continue }
                    try end(previous, at: date, exactly: exactly)
                    touched.append(previous.id)
                case .event(let kind, let identifier, let value):
                    eventID = try insertImportedEvent(kind: kind, batch: batch, date: date, identifier: identifier, value: value)
                case .shared(let kind, let key, let value, let duration):
                    guard kind == SpanRecord.interactionKind else { throw ImportBatch.UnknownKind(kind: kind) }
                    // A second device can report the call after the first report was cut.
                    let pieces = try database.query(
                        "SELECT id FROM span WHERE kind = 'interaction' AND identifier = ? ORDER BY startDate", [key]
                    ) { $0.integer(0) }
                    spanID = pieces.first
                    additionalPieces = pieces.dropFirst()
                    eventID = try database.query("SELECT id FROM event WHERE kind = 'interaction' AND identifier = ?", [key]) { $0.integer(0) }.first
                    if spanID != nil || eventID != nil {
                        outcome.joinedCount += 1
                        outcome.rowCount -= 1
                    } else if let duration {
                        let end = min(date.addingTimeInterval(duration), boundary ?? .distantFuture)
                        spanID = try insertImported(
                            kind: kind, batch: batch, start: date, end: end, resolution: 0, identifier: key, value: value
                        )
                    } else {
                        eventID = try insertImportedEvent(kind: kind, batch: batch, date: date, identifier: key, value: value)
                    }
                }
                guard spanID != nil || eventID != nil else { continue }
                if let spanID {
                    touched.append(spanID)
                    if batch.source == BiomeStream.nowPlaying.source { newPlays[spanID] = record.offset }
                }
                outcome.rowCount += 1
                try database.run(
                    "INSERT INTO importOrigin (segmentID, offset, length, spanID, eventID) VALUES (?, ?, ?, ?, ?)",
                    segmentID, record.offset, record.length, spanID, eventID
                )
                for index in additionalPieces.indices {
                    try database.run(
                        "INSERT INTO importOrigin (segmentID, offset, length, spanID, part) VALUES (?, ?, ?, ?, ?)",
                        segmentID, record.offset, record.length, additionalPieces[index], index
                    )
                }
            }
            // Neither a pause nor a stretch that the user deleted holds any of a report. What was
            // deleted up to a time has no report from before it that goes on.
            let deleted = try deletedPeriods().filter { $0.start > .distantPast }
            if try Self.cut(&touched, by: Self.merged(batch.pauses.ended + deleted), in: database) { try deleteOrphanedRows() }
            if batch.source == BiomeStream.nowPlaying.source {
                let removed = try Self.separatePlays(of: batch.deviceID, changed: touched, in: database)
                // A pause may have split the report first. Count one record,
                // and only if the recording replaced its last remaining piece.
                for (id, offset) in newPlays where removed.contains(id) {
                    guard try database.query(
                        "SELECT 1 FROM importOrigin WHERE segmentID = ? AND offset = ? LIMIT 1", [segmentID, offset], map: { _ in true }
                    ).isEmpty else { continue }
                    outcome.recordedCount += 1
                    outcome.rowCount -= 1
                }
            }
            // Never expose an open state in a pause between batches of an interrupted pass.
            if let since = batch.pauses.ongoingSince { try cutImportedStates(at: since) }
            try importRevision.check(revision)
            try database.run("UPDATE importSegment SET recordCount = MAX(recordCount, ?) WHERE id = ?", batch.recordCount, segmentID)
            beforeCommit()
            return outcome
        }
    }

    /// A closed interval of playback. A pending report or one ended only for a
    /// pause may still change either way. Its original start must survive until
    /// the source says where it ended.
    private struct PlayInterval {
        let id: Int64
        let start: Date
        let end: Date
        let resolution: TimeInterval
        let item: NowPlayingValue
    }

    /// Check the device first, then seek to each changed row by its ID. An
    /// IN list can make SQLite scan every play of the device for those IDs.
    static let changedPlayRange = """
        SELECT MIN(span.startDate), MAX(span.endDate)
        FROM device CROSS JOIN json_each(?1) AS changed CROSS JOIN span ON span.id = changed.value
        WHERE device.id = ?2 AND device.identifier IS NOT NULL AND span.deviceID = device.id
            AND span.kind = 'nowPlaying' AND span.endDate > span.startDate
        HAVING MIN(span.startDate) IS NOT NULL
        """

    /// Closed plays intersecting a changed interval. The end index bounds
    /// both sides of the first range. Only an older change can have a play
    /// across its far edge. Look up just that instant in the time index.
    static let intersectingPlays = """
        SELECT id, startDate, endDate, resolution, value, source = ?4
        FROM span INDEXED BY span_nowPlayingEnd
        WHERE kind = 'nowPlaying' AND deviceID = ?1 AND endDate > ?2 AND endDate <= ?3 AND endDate > startDate
            AND (source = ?4 OR source IN \(nowPlayingSources))
        UNION ALL
        SELECT span.id, span.startDate, span.endDate, span.resolution, span.value, span.source = ?4
        FROM (
            SELECT 1 FROM span INDEXED BY span_nowPlayingEnd
            WHERE kind = 'nowPlaying' AND deviceID = ?1 AND endDate > ?3 LIMIT 1
        ) CROSS JOIN spanTime AS edge CROSS JOIN span ON span.id = edge.id
        WHERE edge.startDate <= ?3 AND edge.endDate >= ?3 AND span.startDate < ?3 AND span.endDate > ?3
            AND span.kind = 'nowPlaying' AND span.deviceID = ?1 AND (span.source = ?4 OR span.source IN \(nowPlayingSources))
        ORDER BY 2
        """

    /// Sweep the two sequences by start date, removing exactly the recorded time
    /// of the same item. A report can straddle any number of recordings. Both its
    /// first and last pieces, and all the gaps between, belong to the report.
    @discardableResult
    private static func separatePlays(
        of deviceID: Int64, changed ids: [Int64]? = nil, in database: SQLiteDatabase
    ) throws -> Set<Int64> {
        let query: String
        let bindings: [(any SQLiteBindable)?]
        if let ids {
            // Only a Mac that recorded its own plays has a hardware identifier.
            guard !ids.isEmpty, let range = try database.query(
                changedPlayRange, [StateReading.encoded(ids), deviceID], map: { ($0.date(0), $0.date(1)) }
            ).first else { return [] }
            query = intersectingPlays
            bindings = [deviceID, range.0, range.1, BiomeStream.nowPlaying.source]
        } else {
            // The migration reads one device at a time, using the columns and
            // source names at originsOfPausedReports.
            query = """
                SELECT id, startDate, endDate, resolution, value, source = 'Biome.Media.NowPlaying'
                FROM span INDEXED BY span_nowPlaying
                WHERE deviceID = ? AND kind = 'nowPlaying' AND endDate > startDate
                    AND source IN ('Biome.Media.NowPlaying', 'NowPlayingHelper', 'NowPlayingScript')
                ORDER BY startDate
                """
            bindings = [deviceID]
        }
        let pending = try cutStates(in: database)
        let plays = try database.query(query, bindings) { row -> (play: PlayInterval, reported: Bool)? in
            let id = row.integer(0), end = row.date(2)
            if let pending, pending.date == end, pending.spans.contains(id) { return nil }
            guard let item = try? JSONDecoder().decode(NowPlayingValue.self, from: Data(row.text(4).utf8)) else { return nil }
            return (PlayInterval(id: id, start: row.date(1), end: end, resolution: row.double(3), item: item), row.bool(5))
        }.compactMap { $0 }
        let recorded = plays.compactMap { $0.reported ? nil : $0.play }
        var first = recorded.startIndex
        var removed: Set<Int64> = []
        for (report, reported) in plays where reported {
            while first < recorded.endIndex, recorded[first].end <= report.start { first += 1 }
            var covered: [DateInterval] = []
            var uncertainty = [report.start: report.resolution, report.end: report.resolution]
            for play in recorded[first...] {
                if play.start >= report.end { break }
                if play.end > report.start, play.item.isSameItem(as: report.item) {
                    covered.append(DateInterval(start: play.start, end: play.end))
                    uncertainty[play.start] = max(uncertainty[play.start] ?? 0, play.resolution)
                    uncertainty[play.end] = max(uncertainty[play.end] ?? 0, play.resolution)
                }
            }
            guard var parts = pieces(of: (report.start, report.end, report.resolution), outside: covered) else { continue }
            // The span holds one resolution for both edges. Carry the coarser
            // of the two observations that supplied the surviving boundaries.
            for i in parts.indices {
                let start = parts[i].start, end = parts[i].end ?? report.end
                parts[i].resolution = max(uncertainty[start] ?? 0, uncertainty[end] ?? 0)
            }
            if try replaceImportedSpan(report.id, with: parts, in: database).isEmpty { removed.insert(report.id) }
        }
        if !removed.isEmpty {
            try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('orphanedRowsLeft', '1')")
        }
        return removed
    }

    /// A late change can name a different app from the one whose state it ends.
    /// A pause or app exclusion supplied a cut, not the time the source ended it.
    private static let endedByRule = """
        EXISTS (
            SELECT 1 FROM span AS rule WHERE rule.startDate = span.endDate AND (
                (rule.kind = '\(SpanRecord.exclusionKind)'
                    AND reportedIdentifier(rule.identifier) = reportedIdentifier(json_extract(span.value, '$.bundleID')))
                OR (rule.kind = '\(SpanRecord.unavailableKind)' AND rule.identifier = '\(ActivityRecorder.logIdentifier)'
                    AND json_extract(rule.value, '$.reason') = '\(ActivityRecorder.pausedReason)')
            )
        )
        """

    /// Each state of this kind replaces the one before it. Seek to its last
    /// reported start rather than scanning all ends later than an old report.
    static func previousStateQuery(_ kind: String) throws -> String {
        let states = try importedStates(kind)
        return """
            SELECT id, identifier, value, startDate, endDate, resolution,
                   endDate IS NOT NULL AND (endDate = ?4 OR \(endedByRule)),
                   endDate IS NOT NULL AND EXISTS (
                       SELECT 1 FROM importOrigin AS earlier
                       JOIN importOrigin AS later ON earlier.segmentID = later.segmentID AND earlier.offset = later.offset
                       JOIN span AS piece ON piece.id = later.spanID
                       WHERE earlier.spanID = span.id AND piece.startDate > ?3
                   )
            FROM span INDEXED BY span_\(kind) WHERE \(states) AND startDate <= ?3
            ORDER BY startDate DESC LIMIT 1
            """
    }

    private struct PreviousState {
        let id: Int64
        let identifier: String?
        let value: String
        let start: Date
        let end: Date?
        let resolution: TimeInterval
        let cut: Bool
        let continues: Bool
    }

    private func previousState(
        _ kind: String, of batch: ImportBatch, at date: Date, boundary: Date?, refineEstimate: Bool
    ) throws -> PreviousState? {
        let state = try database.query(Self.previousStateQuery(kind), [batch.deviceID, batch.source, date, boundary]) {
            PreviousState(
                id: $0.integer(0), identifier: $0.optionalText(1), value: $0.text(2), start: $0.date(3),
                end: $0.isNull(4) ? nil : $0.date(4), resolution: $0.double(5), cut: $0.bool(6), continues: $0.bool(7)
            )
        }.first
        guard let state, let end = state.end, !state.continues else { return state }
        return end > date && (state.cut || (refineEstimate && state.resolution > 0)) ? state : nil
    }

    /// An end inside a removed interval leaves the preceding piece intact but
    /// prevents the original report from resuming after that interval.
    private func end(_ previous: PreviousState, at end: Date, exactly: Bool) throws {
        if previous.end.map({ $0 > end }) ?? true {
            try database.run(
                "UPDATE span SET endDate = ?, resolution = ? WHERE id = ?",
                end, exactly ? 0 : end.timeIntervalSince(previous.start), previous.id
            )
        }
        guard previous.continues else { return }
        try database.run(
            """
            DELETE FROM span WHERE id IN (
                SELECT later.spanID FROM importOrigin AS earlier
                JOIN importOrigin AS later ON earlier.segmentID = later.segmentID AND earlier.offset = later.offset
                JOIN span AS piece ON piece.id = later.spanID
                WHERE earlier.spanID = ? AND piece.startDate > ?
            )
            """, previous.id, end
        )
    }

    /// The condition that picks the states of one kind that one source reported of one
    /// device, with the device and the source as the statement's first two parameters. The
    /// kind is written into the statement, since the index of each kind is chosen by it.
    private static func importedStates(_ kind: String) throws -> String {
        guard importedStateKinds.contains(kind) else { throw ImportBatch.UnknownKind(kind: kind) }
        return "kind = '\(kind)' AND deviceID = ?1 AND source = ?2"
    }

    private func insertImported(
        kind: String, batch: ImportBatch, start: Date, end: Date?, resolution: TimeInterval, identifier: String?, value: String
    ) throws -> Int64 {
        try database.run(
            """
            INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            kind, batch.deviceID, start, end, resolution, identifier, value, batch.source, UUID.timeOrdered()
        )
        return try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
    }

    private func insertImportedEvent(kind: String, batch: ImportBatch, date: Date, identifier: String?, value: String) throws -> Int64 {
        try database.run(
            "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, ?, ?)",
            kind, batch.deviceID, date, identifier, value, batch.source
        )
        return try database.query("SELECT last_insert_rowid()") { $0.integer(0) }.first ?? 0
    }

    // MARK: Pauses and what was reported

    /// The condition that picks the rows the system reported, from its own store.
    private static let importedSource = "source LIKE '\(BiomeStream.sourcePrefix)%'"
    /// The property that names the imported states, of every device, that a pause still going on cut at its
    /// start, which go on once it ends unless a record says otherwise.
    private static let cutStatesProperty = "importedStatesCut"

    /// The states of a device that a pause still going on cut at its start.
    private struct CutStates {
        let date: Date
        var spans: [Int64]
    }

    /// The stretches in which the user paused recording on a device.
    func recordingPauses(deviceID: Int64) throws -> RecordingPauses {
        try Self.recordingPauses(in: database, deviceID: deviceID)
    }

    private static func recordingPauses(in database: SQLiteDatabase, deviceID: Int64) throws -> RecordingPauses {
        var pauses = RecordingPauses()
        for (start, end) in try database.query(
            """
            SELECT startDate, endDate FROM span INDEXED BY span_logUnavailable
            WHERE kind = '\(SpanRecord.unavailableKind)' AND identifier = '\(ActivityRecorder.logIdentifier)' AND deviceID = ?
                AND json_extract(value, '$.reason') = ?
            ORDER BY startDate
            """,
            [deviceID, ActivityRecorder.pausedReason],
            map: { ($0.date(0), $0.isNull(1) ? nil : $0.date(1) as Date?) }
        ) {
            // Spans that meet are one pause: the log writes one at each launch while it goes on.
            var (start, end) = (start, end)
            if let last = pauses.ended.last, last.end >= start {
                start = last.start
                end = end.map { max($0, last.end) }
                pauses.ended.removeLast()
            }
            if let end {
                if end > start { pauses.ended.append(DateInterval(start: start, end: end)) }
            } else {
                pauses.ongoingSince = start
            }
        }
        return pauses
    }

    /// A checkpoint only knew the pause up to that instant. Reconcile reports
    /// already in the library with the full pause recovered at this launch.
    private func recoverImportedPause(_ pause: DateInterval) throws {
        try database.run(
            "DELETE FROM event WHERE date >= ? AND date < ? AND \(Self.importedSource)", pause.start, pause.end
        )
        var closed = try database.query(
            """
            SELECT span.id FROM spanTime CROSS JOIN span ON span.id = spanTime.id
            WHERE spanTime.startDate <= ?1 AND spanTime.endDate >= ?2
                AND span.startDate < ?1 AND span.endDate > ?2 AND \(Self.importedSource)
            """, [pause.end, pause.start]
        ) { $0.integer(0) }
        // An earlier cut may have resumed an open state at the checkpoint.
        // Keep its pre-pause ID so a later resumption can still find this report.
        try database.run(
            """
            UPDATE span SET endDate = NULL WHERE endDate = ?1 AND id IN (
                SELECT original.spanID FROM span AS later
                JOIN importOrigin AS resumed ON resumed.spanID = later.id
                JOIN importOrigin AS original ON original.segmentID = resumed.segmentID AND original.offset = resumed.offset
                WHERE later.endDate IS NULL AND later.startDate >= ?1 AND later.startDate < ?2
            )
            """, pause.start, pause.end
        )
        // An open report from the missing part has no observation outside the pause.
        let removed = try database.query(
            """
            DELETE FROM span WHERE endDate IS NULL AND startDate >= ? AND startDate < ? AND \(Self.importedSource)
            RETURNING kind
            """, [pause.start, pause.end]
        ) { $0.text(0) }
        if try Self.cut(&closed, by: [pause], in: database) || removed.contains(SpanRecord.nowPlayingKind) {
            try deleteOrphanedRows()
        }
        try cutImportedStates(at: pause.start)
    }

    /// The log owns these transitions even while the store cannot be read. Unlike
    /// a pass, an earlier transition cannot be superseded by a later one.
    private func applyImportBoundary(deviceID: Int64) throws {
        let pauses = try recordingPauses(deviceID: deviceID)
        // Only existing states are reconciled here. An open switch interval also
        // excludes a state dated exactly at the start of that interval.
        let boundaries = try importBoundaries(deviceID: deviceID, through: .distantFuture)
        try prepareImportedStates(deviceID: deviceID, pauses: pauses, boundaries: boundaries, revision: nil)
    }

    /// Ends at `date`, the start of a pause still going on, the states that the system
    /// reported of any device and that are still open, and notes them, so that they go on
    /// when the pause ends (`prepareImportedStates`).
    private func cutImportedStates(at date: Date) throws {
        var cut = try Self.cutStates(in: database) ?? CutStates(date: date, spans: [])
        guard cut.date == date else { return }
        let ended = try database.query(
            """
            UPDATE span SET endDate = ?1 WHERE id IN (
                SELECT id FROM span INDEXED BY span_open WHERE endDate IS NULL AND startDate < ?1 AND \(Self.importedSource)
            )
            RETURNING id
            """,
            [date]
        ) { $0.integer(0) }
        guard !ended.isEmpty else { return }
        cut.spans += ended
        // As the checkpoint is kept: numbers that read back as they were written.
        try database.run(
            "INSERT OR REPLACE INTO property (name, value) VALUES (?, ?)", Self.cutStatesProperty,
            ([cut.date.timeIntervalSince1970.description] + cut.spans.map(String.init)).joined(separator: " ")
        )
    }

    /// A pause can resume an earlier state. Turning off its source ends it even
    /// if the system never sends another record for that device. The pass goes on from the
    /// states, so what changes is committed when this returns. Most passes change nothing.
    func prepareImportedStates(deviceID: Int64, pauses: RecordingPauses, boundaries: ImportBoundaries, revision: Int?) throws {
        let cut = try Self.cutStates(in: database)
        let resume = cut?.date == pauses.ongoingSince ? nil : cut
        typealias OpenState = (id: Int64, device: Int64, kind: String, start: Date, app: String?)
        func openStates() throws -> [OpenState] {
            try database.query(
                """
                SELECT id, deviceID, kind, startDate, json_extract(value, '$.bundleID') FROM span INDEXED BY span_open
                WHERE endDate IS NULL AND \(Self.importedSource)
                """
            ) { ($0.integer(0), $0.integer(1), $0.text(2), $0.date(3), $0.optionalText(4)) }
        }
        // This Mac's pauses leave out what every device reported in them.
        func isInEndedPause(_ state: OpenState) -> Bool { pauses.ended.last.map { state.start < $0.end } ?? false }
        /// When a switch or an exclusion ended the state.
        func boundary(of state: OpenState) -> Date? {
            let intervals = boundaries.intervals(
                forLocalPlay: state.device == deviceID && state.kind == SpanRecord.nowPlayingKind, pausedSince: pauses.ongoingSince
            )
            let turnedOff = intervals.first { $0.end > state.start }?.start
            let excluded = boundaries.exclusions(of: state.app).first { $0.end > state.start }?.start
            return [turnedOff, excluded].compactMap({ $0 }).min()
        }
        let changes = try openStates().contains { state in
            isInEndedPause(state) || boundary(of: state) != nil || pauses.ongoingSince.map { state.start < $0 } ?? false
        }
        guard resume != nil || changes else { return }
        try change(importing: revision) {
            recordingChanged()
            var touched: [Int64] = []
            if let resume {
                for id in resume.spans {
                    touched += try database.query(
                        "UPDATE span SET endDate = NULL WHERE id = ? AND endDate = ? RETURNING id", [id, resume.date]
                    ) { $0.integer(0) }
                }
                try database.run("DELETE FROM property WHERE name = ?", Self.cutStatesProperty)
            }
            var removedPlay = false
            for state in try openStates() {
                if isInEndedPause(state) { touched.append(state.id) }
                guard let boundary = boundary(of: state) else { continue }
                if boundary <= state.start {
                    try database.run("DELETE FROM span WHERE id = ?", state.id)
                    if state.kind == SpanRecord.nowPlayingKind { removedPlay = true }
                } else {
                    try database.run("UPDATE span SET endDate = ?, resolution = 0 WHERE id = ?", boundary, state.id)
                    touched.append(state.id)
                }
            }
            if try Self.cut(&touched, by: pauses.ended, in: database) || removedPlay { try deleteOrphanedRows() }
            try Self.separatePlays(of: deviceID, changed: touched, in: database)
            if let since = pauses.ongoingSince { try cutImportedStates(at: since) }
        }
    }

    private static func cutStates(in database: SQLiteDatabase) throws -> CutStates? {
        let parts = try database.query("SELECT value FROM property WHERE name = ?", [Self.cutStatesProperty]) { $0.text(0) }.first?
            .split(separator: " ") ?? []
        guard let seconds = parts.first.flatMap({ Double($0) }) else { return nil }
        return CutStates(date: Date(timeIntervalSince1970: seconds), spans: parts.dropFirst().compactMap { Int64($0) })
    }

    /// Takes out of the spans the times of the pauses, which are in order: a span within a
    /// pause goes, one that crosses a pause's edge ends or begins at it, and one that goes
    /// across a whole pause is two, before it and after it. A span of no length at a pause's
    /// edge goes. The IDs of new pieces join the list for further cuts.
    /// - Returns: Whether a play was removed and its text may no longer be in use.
    private static func cut(_ spanIDs: inout [Int64], by pauses: [DateInterval], in database: SQLiteDatabase) throws -> Bool {
        guard !pauses.isEmpty else { return false }
        var removedPlay = false
        for id in Set(spanIDs) {
            guard let span = try database.query(
                "SELECT startDate, endDate, resolution, kind FROM span WHERE id = ?", [id],
                map: { ($0.date(0), $0.isNull(1) ? nil : $0.date(1) as Date?, $0.double(2), $0.text(3)) }
            ).first, let pieces = pieces(of: (span.0, span.1, span.2), outside: pauses) else { continue }
            if pieces.isEmpty && span.3 == SpanRecord.nowPlayingKind { removedPlay = true }
            spanIDs += try replaceImportedSpan(id, with: pieces, in: database).dropFirst()
        }
        return removedPlay
    }

    /// Keep the original ID for the first remaining piece. All the records that
    /// named this span name each additional piece, even after an earlier one goes.
    static func replaceImportedSpan(
        _ id: Int64, with pieces: [(start: Date, end: Date?, resolution: TimeInterval)], in database: SQLiteDatabase
    ) throws -> [Int64] {
        guard let first = pieces.first else {
            try database.run("DELETE FROM span WHERE id = ?", id)
            return []
        }
        try database.run("UPDATE span SET startDate = ?, endDate = ?, resolution = ? WHERE id = ?", first.start, first.end, first.resolution, id)
        var ids = [id]
        for piece in pieces.dropFirst() {
            let inserted = try database.query(
                """
                INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                SELECT kind, deviceID, ?, ?, ?, identifier, value, source, ? FROM span WHERE id = ?
                RETURNING id
                """, [piece.start, piece.end, piece.resolution, UUID.timeOrdered(), id]
            ) { $0.integer(0) }
            guard let newID = inserted.first else { continue }
            try database.run(
                """
                INSERT INTO importOrigin (segmentID, offset, length, spanID, part)
                SELECT segmentID, offset, length, ?, (
                    SELECT MAX(part) + 1 FROM importOrigin AS piece
                    WHERE piece.segmentID = origin.segmentID AND piece.offset = origin.offset
                ) FROM importOrigin AS origin WHERE spanID = ?
                """, newID, id
            )
            ids.append(newID)
        }
        return ids
    }

    /// The parts of a span outside the pauses, or `nil` when no pause touches it. The end of
    /// a part at a pause's start is exact; the last part keeps the span's end.
    private static func pieces(
        of span: (start: Date, end: Date?, resolution: TimeInterval), outside pauses: [DateInterval]
    ) -> [(start: Date, end: Date?, resolution: TimeInterval)]? {
        if span.end == span.start {
            // A begin and end moved to the instant of resumption leave no state there.
            return pauses.contains { $0.start <= span.start && span.start <= $0.end } ? [] : nil
        }
        var pieces: [(start: Date, end: Date?, resolution: TimeInterval)] = []
        var from = span.start
        var isCut = false
        for pause in pauses where pause.end > from {
            if let end = span.end, pause.start >= end { break }
            isCut = true
            if pause.start > from { pieces.append((from, pause.start, 0)) }
            from = pause.end
        }
        guard isCut else { return nil }
        if let end = span.end {
            if end > from { pieces.append((from, end, span.resolution)) }
        } else {
            pieces.append((from, nil, span.resolution))
        }
        return pieces
    }

    /// Says that a source cannot be read, with what of its format differs, or with `nil`
    /// that it is read again: a span of the kind that says a source was not available, from
    /// the moment it was found until the moment it is read again.
    /// - Returns: Whether anything changed.
    @discardableResult
    func setImportFault(_ detail: String?, ofSource source: String, deviceID: Int64, recordedBy recorder: String, at date: Date, revision: Int) throws -> Bool {
        let value = detail.map { StateReading.encoded(["reason": "formatChanged", "detail": $0]) }
        let open = try database.query(
            "SELECT id, value FROM span WHERE endDate IS NULL AND kind = ? AND identifier = ? AND source = ?",
            [SpanRecord.unavailableKind, source, recorder]
        ) { ($0.integer(0), $0.text(1)) }
        guard open.map(\.1) != [value].compactMap({ $0 }) else { return false }
        try change(importing: revision) {
            for (id, _) in open {
                try database.run("UPDATE span SET endDate = MAX(?, startDate) WHERE id = ?", date, id)
            }
            if let value {
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    VALUES (?, ?, ?, NULL, 0, ?, ?, ?, ?)
                    """,
                    SpanRecord.unavailableKind, deviceID, date, source, value, recorder, UUID.timeOrdered()
                )
            }
        }
        return true
    }

    // MARK: Links

    /// The moment a link stands for, as search gives a moment for what it finds: a moment's
    /// own time; the last frame of a window span, or the last instant it held (the present while it
    /// holds); the last moment a passage was there; the last moment a window of the app,
    /// site, page or file was in front. `nil` when the library holds nothing it names.
    func date(of link: LibraryLink, pause: @Sendable () async throws -> Void = pauseBetweenParts) async throws -> Date? {
        switch link {
        case .moment(let date):
            return try pictureDate(writtenAs: date) ?? date
        case .span(let uuid):
            guard let span = try span(uuid: uuid) else { return nil }
            if let frame = try lastFrame(ofWindowSpan: span.id) { return frame.date }
            let last = span.endDate.map(Self.lastMoment(before:)) ?? Date()
            return Self.hiddenApps == nil ? last : Self.linkedMoment(from: span.startDate, through: last)
        case .passage(let hash):
            guard let passage = try passage(hash: hash) else { return nil }
            return passage.lastDate
        case .app(let bundleID):
            // An excluded app is answered as one never recorded, without reading its windows.
            if Self.hiddenApps?.isExcluded(bundleID) == true { return nil }
            // `span_windowApplication` leads straight to the app's windows in front.
            return try await lastFrontWindow(
                among: "json_extract(value, '$.bundleID') = ?1 AND json_extract(value, '$.isFront') = 1", by: "span_windowApplication", meeting: "1", bundleID,
                pause: pause
            )
        case .site(let host):
            return try await lastFrontWindow(
                among: Self.isFrontWindow, by: "span_frontWindow", meeting: "instr(lower(json_extract(value, '$.url')), ?1) > 0", host, pause: pause
            ) { $0.url.flatMap(SiteRecord.host(of:)) == host }
        case .page(let address):
            return try await lastFrontWindow(among: Self.isFrontWindow, by: "span_frontWindow", meeting: "json_extract(value, '$.url') = ?1", address, pause: pause)
        case .file(let path):
            return try await lastFrontWindow(among: Self.isFrontWindow, by: "span_frontWindow", meeting: "json_extract(value, '$.document') = ?1", path, pause: pause)
        }
    }

    /// A passage by the hash of its text, with the first and last moments it was there.
    func passage(hash: Data) throws -> PassageRecord? {
        guard let id = try hashes.passages.row(withHash: hash),
              let text = try database.query("SELECT \(BlockedColumn.passageText.value(of: "?1"))", [id], map: { $0.text(0) }).first
        else { return nil }
        let readings = try readings(ofPassage: id)
        let last = try moments(of: readings, windows: WindowCondition(), prefersPictures: false).values.map(\.date).max()
        return PassageRecord(id: id, hash: hash, text: text, firstDate: try firstDate(of: readings), lastDate: last)
    }

    /// The readings that hold a passage: through its entries, and as a part of a window's description.
    func readings(ofPassage id: Int64) throws -> [Int64] {
        try database.query(
            """
            \(EntryUseIndex.eachPart { "SELECT use.readingID FROM entry JOIN \($0) AS use ON use.entryID = entry.id WHERE entry.passageID = ?1" })
            UNION
            SELECT readingID FROM readingPassage WHERE passageID = ?1 AND entryID IS NULL
            """,
            [id]
        ) { $0.integer(0) }
    }

    /// The first time a frame or span held any of the readings.
    private func firstDate(of readings: [Int64]) throws -> Date? {
        guard !readings.isEmpty else { return nil }
        let identifiers = Self.jsonArray(readings)
        let frames = try database.query(
            "SELECT MIN(shown.date) FROM \(Self.viewableFrames) WHERE shown.readingID IN (SELECT value FROM json_each(?1))", [identifiers]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
        let spans = try database.query(
            """
            SELECT MIN((
                SELECT span.startDate FROM span INDEXED BY span_reading
                WHERE json_extract(span.value, '$.reading') = reading.value
                ORDER BY span.startDate LIMIT 1
            )) FROM json_each(?1) AS reading
            """,
            [identifiers]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
        return [frames, spans].compactMap(\.self).min()
    }

    /// A closed span ends just outside the moments it names. Use the preceding
    /// representable timestamp in the database's clock, the same one the lookup binds.
    nonisolated static func lastMoment(before end: Date) -> Date {
        let previous = Date(timeIntervalSince1970: end.timeIntervalSince1970.nextDown)
        return previous < end ? previous : Date(timeIntervalSinceReferenceDate: end.timeIntervalSinceReferenceDate.nextDown)
    }

    /// The latest moment from `start` through `last` that a link to it opens at once written and
    /// read again (`LibraryLink.moment(of:)`, to the millisecond), so that the link opens
    /// inside that time; `nil` when the time is shorter than a millisecond and holds none.
    nonisolated static func linkedMoment(from start: Date, through last: Date) -> Date? {
        func readAgain(_ date: Date) -> Date? {
            guard case .moment(let read) = LibraryLink(url: LibraryLink.moment(of: date).url()) else { return nil }
            return read
        }
        // A time read again is written again as it is, so that its own link opens at it too.
        let milliseconds = (last.timeIntervalSince1970 * 1000).rounded(.down)
        for back in 0..<3 {
            if let read = readAgain(Date(timeIntervalSince1970: (milliseconds - Double(back)) / 1000)), read <= last, read >= start, readAgain(read) == read {
                return read
            }
        }
        return nil
    }

    /// The first moment a span that held at `date` can end at: the following representable
    /// timestamp in the database's clock.
    nonisolated static func firstMoment(after date: Date) -> Date {
        let next = Date(timeIntervalSince1970: date.timeIntervalSince1970.nextUp)
        return next > date ? next : Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextUp)
    }

    /// The exact time of the picture whose time is written as `date`: to the millisecond,
    /// rounded up (`LibraryLink.moment(of:)`). A picture taken while no window in front is known,
    /// or as one closed, is shown at its own instant only, which the written time is just after.
    private func pictureDate(writtenAs date: Date) throws -> Date? {
        try database.query(
            "SELECT MAX(date) FROM frame WHERE date >= ? AND date <= ?",
            [date.addingTimeInterval(-LibraryLink.writtenPrecision), date]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
    }

    /// The last frame of a window span, when it was in front and recorded.
    private func lastFrame(ofWindowSpan spanID: Int64) throws -> FrameReference? {
        try database.query(
            "SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins) WHERE frame.windowSpanID = ? ORDER BY frame.id DESC LIMIT 1",
            [spanID], map: Self.frameReference
        ).first
    }

    /// The last moment a window in front matched, newest window first: its last frame, or,
    /// when it has none, the last moment it held.
    /// - Parameters:
    ///   - range: The windows that `index` leads to, in SQL, newest first. The index is named,
    ///     since one on the kind alone can seem shorter to SQLite and reads every window.
    ///   - condition: What the windows must also meet, in SQL. Both can use the parameter `?1`.
    ///   - matches: What the window must also meet, for what SQL can only narrow.
    ///   - pause: Lets the library go between two pages of the walk.
    private func lastFrontWindow(
        among range: String, by index: String, meeting condition: String, _ value: String, pause: @Sendable () async throws -> Void,
        where matches: ((WindowValue) -> Bool)? = nil
    ) async throws -> Date? {
        let isAgents = Self.hiddenApps != nil
        // Many windows of the range can fail the condition or the further test, and for an
        // agent a window too short to be linked to is not the one either. A page is the next
        // windows of the range after the last one read, by the index, whatever they meet, so
        // that what a page reads is bounded however few meet the condition; the library is
        // free between two pages. A page is larger each time, up to a few milliseconds. For an
        // agent a page counts the permitted windows only, and also reads the hidden ones between
        // them: the time that follows hidden rows.
        var before = (start: Double.infinity, id: Int64.max)
        var size = 16
        while true {
            let windows = try database.query(
                """
                SELECT id, startDate, endDate, CASE WHEN \(condition) THEN value END FROM (
                    SELECT id, startDate, endDate, value FROM span INDEXED BY \(index) WHERE kind = 'window' AND \(range) AND (startDate, id) < (?3, ?4)
                    ORDER BY startDate DESC, id DESC LIMIT ?2
                )
                ORDER BY startDate DESC, id DESC
                """,
                [value, size, before.start, before.id]
            ) { (id: $0.integer(0), start: $0.double(1), end: $0.isNull(2) ? nil : $0.double(2), value: $0.optionalText(3)) }
            for found in windows {
                guard let value = found.value else { continue }
                if let matches {
                    guard let window = try? JSONDecoder().decode(WindowValue.self, from: Data(value.utf8)), matches(window) else { continue }
                }
                if let frame = try lastFrame(ofWindowSpan: found.id) { return frame.date }
                let last = found.end.map { Self.lastMoment(before: Date(timeIntervalSince1970: $0)) } ?? Date()
                // For an agent the window keeps its own time: the picture before it can be of
                // another app, whose own picture was hidden.
                guard !isAgents else {
                    guard let moment = Self.linkedMoment(from: Date(timeIntervalSince1970: found.start), through: last) else { continue }
                    return moment
                }
                if let frame = try frame(at: last), frame.date <= last { return frame.date }
                return last
            }
            guard windows.count == size, let oldest = windows.last else { return nil }
            before = (oldest.start, oldest.id)
            size = min(size * 2, Self.frontWindowPageSize)
            try await pause()
        }
    }

    /// How many windows a walk over windows in front reads while the library is held.
    static let frontWindowPageSize = 4_096

    private static let spanColumns = spanColumns(of: nil)

    /// The columns of a span that `spanRecord` reads, of the table named when there is one.
    private static func spanColumns(of table: String?) -> String {
        ["id", "kind", "deviceID", "startDate", "endDate", "resolution", "identifier", "value", "source", "uuid"]
            .map { column in table.map { "\($0).\(column)" } ?? column }.joined(separator: ", ")
    }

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

    /// The typing that had begun before a time and was still under way at it. A run of typing
    /// is one event, at the time it began, with how long it lasted; one that began more than
    /// an hour before is not looked for.
    func typing(underWayAt date: Date) throws -> [EventRecord] {
        try events(from: date.addingTimeInterval(-3600), to: date).filter { event in
            guard event.kind == InputEventRecorder.typedTextKind, event.date < date,
                  let duration = (try? JSONDecoder().decode(TypingDuration.self, from: Data(event.value.utf8)))?.duration else { return false }
            return event.date.addingTimeInterval(duration) >= date
        }
    }

    private struct TypingDuration: Decodable {
        let duration: Double
    }

    /// When a part of a timeline that begins at `date` ends, so that it holds no more than
    /// `size` spans that begin in it and no more than `size` events, nor pictures when those
    /// are asked for, hidden or not. `nil` when fewer are left.
    func endOfTimelinePart(after date: Date, size: Int = permittedPartSize / 4, withPictures: Bool = false) throws -> Date? {
        let spans = try endOfPart("SELECT startDate FROM span WHERE startDate > ?1 ORDER BY startDate", [date], size: size) { $0.date(0) }
        let events = try endOfPart("SELECT date FROM event WHERE date > ?1 ORDER BY date", [date], size: size) { $0.date(0) }
        let pictures = withPictures ? try endOfPart("SELECT date FROM frame WHERE date > ?1 ORDER BY date", [date], size: size) { $0.date(0) } : nil
        return [spans, events, pictures].compactMap(\.self).min()
    }

    /// When the next span or event begins, or the next picture was taken when those are asked for.
    func firstActivity(after date: Date, withPictures: Bool = false) throws -> Date? {
        try database.query(
            """
            SELECT MIN(first) FROM (
                SELECT * FROM (SELECT startDate AS first FROM span WHERE startDate > ?1 ORDER BY startDate LIMIT 1)
                UNION ALL
                SELECT * FROM (SELECT date FROM event WHERE date > ?1 ORDER BY date LIMIT 1)
                \(withPictures ? "UNION ALL SELECT * FROM (SELECT date FROM frame WHERE date > ?1 ORDER BY date LIMIT 1)" : "")
            )
            """, [date]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
    }

    /// The pictures taken from `start` to `end`, of every display, in order. Those of a movie
    /// still open are left out: nothing can read them yet.
    func frames(from start: Date, to end: Date) throws -> [FrameReference] {
        try database.query(
            """
            SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
            WHERE frame.date >= ? AND frame.date <= ? ORDER BY frame.date, frame.id
            """, [start, end], map: Self.frameReference
        )
    }

    // MARK: Moments

    /// Away from the timeline there is no labeled older picture to rely on.
    /// Require either an exact frame or one from this window, on its display,
    /// with uninterrupted screen recording from the frame to the moment.
    private func recordedPicture(at date: Date) throws -> FrameReference? {
        if let exact = try frame(exactlyAt: date) { return exact }
        guard let active = try frontWindows(from: date, to: date).last else {
            let layout = try screenLayout(around: date, through: Date())
            guard layout.start <= date, date <= layout.end, let detached = layout.detachedFrame(at: layout.offset(for: date)) else { return nil }
            return try frame(id: detached.id)
        }
        guard let picture = try database.query(
            """
            SELECT \(Self.frameColumns) FROM frame \(Self.frameJoins)
            WHERE frame.date BETWEEN ?1 AND \(Self.lookingBack(from: "?2")) AND chunk.displayID = ?3
            ORDER BY frame.date DESC LIMIT 1
            """, [active.startDate, date, Int64(active.displayID)], map: Self.frameReference
        ).first else { return nil }
        return try interruption(from: picture.date, to: date) == nil ? picture : nil
    }

    /// A recording interrupted at a picture can close its window at the same
    /// instant. Recover that picture's own window without moving the moment
    /// back in time or displacing a new window that opened then.
    private func momentSpans(at date: Date, picture: FrameReference?) throws -> [SpanRecord] {
        let candidates = try spans(from: date, to: date)
        guard let picture, picture.date.timeIntervalSince1970 == date.timeIntervalSince1970 else { return candidates }
        var spans = candidates.filter { $0.holds(date, pictureAt: picture.date) }
        guard spans.count < candidates.count, !spans.contains(where: { $0.frontWindowValue != nil }) else { return spans }
        if let window = try database.query(
            """
            SELECT \(Self.spanColumns(of: "span")) FROM frame JOIN span ON span.id = frame.windowSpanID
            WHERE frame.id = ? AND span.endDate = frame.date AND \(Self.isFrontWindow)
            """,
            [picture.id], map: Self.spanRecord
        ).first {
            let index = spans.firstIndex { ($0.startDate, $0.id) > (window.startDate, window.id) } ?? spans.endIndex
            spans.insert(window, at: index)
        }
        return spans
    }

    func moment(at date: Date, reach: TimeInterval = 30) throws -> MomentRecord {
        try moment(at: date, reach: reach, showing: recordedPicture(at: date))
    }

    /// A failed decode may still have recorded text. An explicit result at this instant
    /// can be on a different display from the one chosen by a lookup by date alone.
    /// Use the ruler's timestamp at an exclusive end, where the selected moment
    /// is the last instant before it. Elsewhere require the usual continuity checks.
    func moment(at date: Date, unreadable reference: FrameReference, pictureDate: Date) throws -> MomentRecord {
        let stored = if pictureDate.timeIntervalSince1970 == reference.date.timeIntervalSince1970 {
            try frame(id: reference.id)
        } else {
            try recordedPicture(at: date)
        }
        return try moment(at: date, showing: stored == reference ? stored : nil)
    }

    /// Everything held about a moment: the frame the timeline shows for it, the spans
    /// that held then, the text of the window in front, and the events and markers from
    /// `reach` before it to `reach` after it.
    /// - Parameter displayedFrame: The picture already selected by the timeline. A final
    ///   frame can be stamped at the exclusive end of the window it shows.
    ///   An explicit nil means that the timeline shows no picture.
    func moment(at date: Date, reach: TimeInterval = 30, showing displayedFrame: FrameReference?) throws -> MomentRecord {
        let frame = try displayedFrame.flatMap(frameRecord)
        let spans = try momentSpans(at: date, picture: frame?.reference)
        var windowText: MomentRecord.WindowText?
        if let span = spans.last(where: { $0.kind == WindowContentSource.kind }),
           let value = try? JSONDecoder().decode(WindowContentValue.self, from: Data(span.value.utf8)),
           let reading = value.reading, let text = try Self.reading(id: reading, in: database) {
            windowText = MomentRecord.WindowText(span: span, text: text, isTruncated: value.isTruncated ?? false)
        }
        let surroundings = DateInterval(start: date.addingTimeInterval(-reach), end: date.addingTimeInterval(reach))
        // A sound still being recorded has no end yet; it holds the moment if it began before.
        let sounds = try database.query(
            """
            SELECT \(Self.soundColumns), sound.textState FROM \(Self.soundJoin)
            WHERE sound.track != 'played' AND sound.startDate <= ? AND (sound.endDate IS NULL OR sound.endDate > ?) ORDER BY sound.startDate, sound.id
            """,
            [date, date]
        ) { row in Self.soundRecord(row).map { ($0, TextState(rawValue: row.integer(7)) ?? .notRead) } }.compactMap { $0 }.map { sound, state in
            MomentRecord.Sound(
                id: sound.id, track: sound.track, interval: DateInterval(start: sound.startDate, end: max(sound.startDate, sound.endDate ?? date)),
                textState: try speechState(
                    ofSound: sound.id, state: state, at: Int(date.timeIntervalSince(sound.startDate) * Double(SoundTrack.sampleRate))
                )
            )
        }
        let speech = try speech(of: self.spans(from: surroundings.start, to: surroundings.end, kinds: [SpanRecord.speechKind]))
        // The site the window in front showed.
        let address = spans.lazy.compactMap { $0.frontWindowValue?.url }.first
        let site = try address.flatMap(SiteRecord.host(of:)).flatMap { try self.site(host: $0) }
        // What happened at one moment, and what the system reported of a stretch around it
        // without a length that reaches the moment.
        let events = try events(from: surroundings.start, to: surroundings.end)
        let reported = try self.spans(from: surroundings.start, to: surroundings.end, kinds: [SpanRecord.interactionKind])
            .filter { span in !spans.contains { $0.id == span.id } }
        let imported = Set((spans + reported).filter(\.isImported).map(\.deviceID) + events.filter(\.isImported).map(\.deviceID))
        return MomentRecord(
            date: date, frame: frame, spans: spans + reported, windowText: windowText, surroundings: surroundings,
            sounds: sounds, speech: speech, site: site, events: events,
            markers: try markerDates(from: surroundings.start, to: surroundings.end),
            devices: imported.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: try devices().filter { imported.contains($0.id) }.map { ($0.id, $0) })
        )
    }

    private func frameRecord(of reference: FrameReference) throws -> MomentRecord.Frame? {
        try database.query(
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

    func connectedDisplays(at date: Date) throws -> ConnectedDisplays {
        ConnectedDisplays(values: try spans(from: date, to: date, kinds: [SystemStateSource.displayKind]).filter { !$0.isImported }.compactMap {
            try? JSONDecoder().decode(DisplayValue.self, from: Data($0.value.utf8))
        })
    }

    /// How far before a moment the last picture of another display is looked for.
    private static let stillDisplayReach: TimeInterval = 86_400
    /// Each display has one open movie at most, so this many numbers before a movie is as far
    /// back as one that was still open when it began.
    private static let maximumOpenChunkCount: Int64 = 16

    /// The last picture of each display but `active` by a moment, while the display stayed
    /// connected and recording went on: a display is recorded only when what it shows changes.
    func framesOnOtherDisplays(than active: UInt32, at date: Date) throws -> [MomentRecord.Frame] {
        let reach = date.addingTimeInterval(-Self.stillDisplayReach)
        let breaks = try spans(from: reach, to: date, kinds: ActivityController.unrecordedKinds).filter(ActivityController.isUnrecorded)
        let start = breaks.map { $0.endDate ?? .distantFuture }.max() ?? reach
        guard start <= date else { return [] }
        // The numbers of movies rise with time, so those of the stretch lie between two.
        let ends = try ["ASC", "DESC"].map { order in
            try database.query("SELECT chunkID FROM frame WHERE date BETWEEN ? AND ? ORDER BY date \(order) LIMIT 1", [start, date]) { $0.integer(0) }.first
        }
        guard let first = ends[0], let last = ends[1] else { return [] }
        let chunks = (min(first, last) - Self.maximumOpenChunkCount, max(first, last) + Self.maximumOpenChunkCount)
        let displays = try database.query(
            "SELECT DISTINCT displayID FROM chunk WHERE id BETWEEN ? AND ? AND isSealed = 1 ORDER BY displayID", [chunks.0, chunks.1]
        ) { UInt32($0.integer(0)) }
        let connected = try connectedDisplays(at: date)
        return try displays.filter { $0 != active }.compactMap { display in
            try database.query(
                """
                SELECT \(Self.frameColumns) FROM chunk CROSS JOIN frame ON frame.chunkID = chunk.id
                LEFT JOIN span AS window ON window.id = frame.windowSpanID
                WHERE chunk.id BETWEEN ?1 AND ?2 AND chunk.isSealed = 1 AND chunk.displayID = ?3 AND frame.date BETWEEN ?4 AND ?5
                ORDER BY chunk.id DESC, frame.date DESC LIMIT 1
                """, [chunks.0, chunks.1, Int64(display), start, date], map: Self.frameReference
            ).first.flatMap(frameRecord)
        }.filter(connected.holds)
    }

    /// Whether what a sound holds at `position`, in samples from its start, was transcribed:
    /// by a window there, or by the sound's own state where it has no window there.
    private func speechState(ofSound soundID: Int64, state: TextState, at position: Int) throws -> TextState {
        guard state != .unreadable else { return .unreadable }
        let isTranscribed = try !database.query(
            "SELECT 1 FROM soundWindow WHERE soundID = ? AND start <= ? AND end > ?", [soundID, position, position]
        ) { _ in true }.isEmpty
        return isTranscribed ? .read : state
    }

    // MARK: Deleting

    /// A request of the user's to delete recordings, kept as a row of `deletion` until it is done.
    struct DeletionRequest: Sendable, Equatable {
        let id: Int64
        /// The apps as a JSON array of identifiers; `nil` for all recordings. What else they are
        /// known as is worked out by each run (`identifiers(ofApps:)`), since macOS can be slow
        /// to say it.
        let apps: String?
        /// Where the stretch begins whose recordings are deleted; `nil` for every recording
        /// before the moment.
        var start: Date?
        /// When it was asked for, or where the stretch ends, which is no later. Only what was
        /// recorded before it is deleted, so the request can run again at any time.
        let moment: Date
        let rowsGone: Bool

        /// Whether it deletes all recordings before its moment, while nothing records.
        var clears: Bool { apps == nil && start == nil }
    }

    /// What a pass of deletions did.
    struct DeletionPass: Sendable {
        /// What each request did.
        var requests: [Int64: RecordingsDeletion] = [:]
        /// What the pass deleted of the old recordings, and the problems of the steps that it
        /// takes once for all of them and the requests.
        var old = RecordingsDeletion()
        /// Whether the rows of every recording from before the cutoff are gone. What is left of
        /// them on the disk and in the indexes is cleaned up by every pass, also without a
        /// cutoff.
        var reachedCutoff = false

        /// What the pass deleted in all.
        var deleted: RecordingsDeletion.Counts { requests.values.reduce(into: old.deleted) { $0 += $1.deleted } }
    }

    /// A problem of a request that the user was not told of.
    struct UntoldDeletionProblem: Sendable, Equatable {
        let request: Int64
        /// The problems as the row keeps them.
        let stored: String

        /// Those to tell. What waits for macOS to identify an app goes on by itself, and shows
        /// as being deleted until it is done (`appsBeingDeleted()`).
        var problems: [RecordingsDeletion.Problem] {
            stored.split(separator: ",").map { RecordingsDeletion.Problem(rawValue: String($0)) ?? .recordsNotDeleted }
                .filter { $0 != .appsNotIdentified }
        }
    }

    /// Stores the user's request to delete what was recorded of the apps before `moment`, or of
    /// all recordings with `nil`. Nothing is deleted when it cannot be stored.
    /// - Parameters:
    ///   - bundleIDs: The apps, in any letter case.
    ///   - takesUnnamedFiles: Whether the movies and sounds from before the moment that no row
    ///     names go too, which can hold something of the apps. They are listed with the request,
    ///     so it takes those that were there when the user chose so.
    /// - Returns: Its number.
    func requestDeletion(ofApps bundleIDs: Set<String>?, at moment: Date, takingUnnamedFiles takesUnnamedFiles: Bool = false) throws -> Int64 {
        guard !isClosed else { throw LibraryClosedError() }
        let apps = try bundleIDs.map { String(decoding: try JSONEncoder().encode($0.compactMap(ExcludedApps.storedIdentifier).sorted()), as: UTF8.self) }
        return try change {
            try database.run("INSERT INTO deletion (apps, moment) VALUES (?, ?)", apps, moment)
            let id = database.lastInsertedRowID
            if takesUnnamedFiles {
                for file in try unnamedFiles().files where file.earliest < moment {
                    try database.run("INSERT INTO fileToRemove (path, deletionID) VALUES (?, ?)", file.path, id)
                }
                removalsNoted = true
            }
            return id
        }
    }

    /// Whether there may be movies or sounds from before `moment` that no row names, so that
    /// nothing tells which apps they are from. A folder that cannot be read can hold some.
    func mayHoldUnnamedFiles(before moment: Date) throws -> Bool {
        let found = try unnamedFiles()
        return !found.isWhole || found.files.contains { $0.earliest < moment }
    }

    /// The movies and sounds of the library's own names that no row names, that are not being
    /// written and that no deletion listed yet, and whether every folder could be read.
    private func unnamedFiles() throws -> (files: [RecordingFileRemoval.UnnamedFile], isWhole: Bool) {
        let named = Set(try Self.namedFiles(in: database, at: location).map { $0.lowercased() })
        let listed = Set(try database.query("SELECT path FROM fileToRemove") { $0.text(0).lowercased() })
            .union(filesBeingWritten.map { $0.lowercased() })
        let found = RecordingFileRemoval(location: location).unnamedFiles(named: named, prune: false)
        return (found.files.filter { !listed.contains($0.path.lowercased()) }, found.isWhole)
    }

    /// The apps, as the user chose them, whose recordings are being deleted: those of requests
    /// that have not run yet, or that go on once macOS has said what else an app is known as.
    func appsBeingDeleted() throws -> Set<String> {
        let requests = try database.query("SELECT apps, problem FROM deletion WHERE apps IS NOT NULL") { ($0.text(0), $0.optionalText(1)) }
        return try requests.reduce(into: []) { apps, request in
            let problems = request.1?.split(separator: ",").map(String.init)
            guard problems?.contains(RecordingsDeletion.Problem.appsNotIdentified.rawValue) ?? true else { return }
            apps.formUnion(try JSONDecoder().decode([String].self, from: Data(request.0.utf8)))
        }
    }

    /// The seconds of the shortest stretch that can be deleted: a sound is cut by its packets,
    /// and one much shorter could hold none (`soundKeptBeforeMoment`).
    static let shortestStretch: TimeInterval = 1

    /// Stores the user's request to delete what was recorded of everything in a stretch of
    /// time, from its start up to its end, which is not later than now.
    /// - Returns: Its number, `nil` for a stretch shorter than `shortestStretch`.
    func requestDeletion(from start: Date, to end: Date, now: Date = Date()) throws -> Int64? {
        guard !isClosed else { throw LibraryClosedError() }
        let end = min(end, now)
        guard end.timeIntervalSince(start) >= Self.shortestStretch else { return nil }
        return try change {
            try database.run("INSERT INTO deletion (startDate, moment) VALUES (?, ?)", start, end)
            return database.lastInsertedRowID
        }
    }

    /// The requests that are not done, oldest first.
    func pendingDeletions() throws -> [DeletionRequest] {
        try database.query("SELECT id, apps, startDate, moment, rowsGone FROM deletion ORDER BY id") {
            DeletionRequest(
                id: $0.integer(0), apps: $0.optionalText(1), start: $0.isNull(2) ? nil : $0.date(2), moment: $0.date(3), rowsGone: $0.bool(4)
            )
        }
    }

    /// The problems of requests that the user was not told of, oldest first: those their rows
    /// keep, and those that could not be stored (`unstoredProblems`). They stay untold until the
    /// user has seen them (`markTold(_:)`).
    func untoldDeletionProblems() throws -> [UntoldDeletionProblem] {
        let stored = try database.query("SELECT id, problem FROM deletion WHERE problem IS NOT NULL AND isTold = 0 ORDER BY id") {
            UntoldDeletionProblem(request: $0.integer(0), stored: $0.text(1))
        }
        let unstored = unstoredProblems.filter { request, _ in !stored.contains { $0.request == request } }
            .map { UntoldDeletionProblem(request: $0.key, stored: $0.value) }
        return (stored + unstored).filter { !$0.problems.isEmpty }.sorted { $0.request < $1.request }
    }

    /// Notes that the user has seen the problems. A request that met other problems meanwhile
    /// stays untold.
    func markTold(_ problems: [UntoldDeletionProblem]) throws {
        for told in problems where unstoredProblems[told.request] == told.stored { unstoredProblems[told.request] = nil }
        try change {
            for told in problems {
                try database.run("UPDATE deletion SET isTold = 1 WHERE id = ? AND problem = ?", told.request, told.stored)
            }
        }
    }

    /// The number under which the problems of requests that could not be read are kept
    /// (`keepUnstoredProblems`): no request has it.
    static let unreadRequests: Int64 = 0

    /// Keeps the problems of a request that the user must be told of while they cannot be
    /// stored with it, until the user has seen them.
    func keepUnstoredProblems(_ problems: [RecordingsDeletion.Problem], ofRequest request: Int64) {
        guard !problems.isEmpty else { return }
        unstoredProblems[request] = problems.map(\.rawValue).joined(separator: ",")
    }

    /// Try Again: the problems of every request that is not done are told again when they stay.
    func retryDeletions() throws {
        unstoredProblems = [:]
        try change { try database.run("UPDATE deletion SET problem = NULL, isTold = 0") }
    }

    /// Runs a batch of requests and, with a cutoff, deletes what was recorded before it. Each
    /// step is a turn of its own, so the library answers between them, and each finds its work
    /// in what is stored, so it can be done again.
    ///
    /// The records of all recordings go first, for every such request together, a turn at a
    /// time, once the activity log has ended the states of the run before; `afterClearing`
    /// follows whether that succeeded or not. The records of apps and of stretches go next, then the old
    /// recordings, up to the start of the movies that hold the cutoff
    /// (`retentionBoundary(before:)`), with the sounds that hold that boundary cut at it. What is left on the disk and in the indexes goes last, once for all of
    /// them. Each request is then noted: it goes when it is done, else it keeps its problems. A
    /// problem that cannot be stored with its request, or that comes after the notes, is kept
    /// for the alerts (`keepUnstoredProblems`).
    ///
    /// Capture of the screen and sound and the activity log must be stopped while the records
    /// of all recordings are cleared. The activity log must have committed what it holds before
    /// the records of apps and of stretches go (`mayDeleteRecordsOfApps`): after a failed commit
    /// it writes again what it held.
    func runDeletions(
        _ batch: [DeletionRequest], before cutoff: Date? = nil, mayDeleteRecordsOfApps: Bool = true,
        afterClearing: @Sendable () async -> Void = {}, removeEntryVectors: @Sendable () async throws -> Void = {}
    ) async -> DeletionPass {
        // What asked for the pass may have held the library: others are answered first.
        await Task.yield()
        var pass = DeletionPass()
        for request in batch { pass.requests[request.id] = RecordingsDeletion() }
        let clears = batch.filter { $0.clears && !$0.rowsGone }
        if let last = clears.last, let moment = clears.map(\.moment).max() {
            let cleared = await clear(before: moment, requests: clears.map(\.id))
            // What went is counted once.
            for request in clears { pass.requests[request.id] = request == last ? cleared : RecordingsDeletion(problems: cleared.problems) }
            await afterClearing()
        }
        for request in batch where !request.clears && !request.rowsGone {
            guard !isEnding else { return pass }
            var result = RecordingsDeletion()
            if let start = request.start {
                await deleteStretch(from: start, of: request, mayDeleteRecords: mayDeleteRecordsOfApps, into: &result)
            } else {
                await deleteRows(of: request, mayDeleteRecordsOfApps: mayDeleteRecordsOfApps, into: &result)
            }
            pass.requests[request.id] = result
        }
        var oldBefore: Date?
        if let cutoff {
            do {
                // A sound that holds the boundary is cut there first, as a request cuts one at
                // its moment. One still being recorded holds the boundary back instead.
                let boundary = try retentionBoundary(before: cutoff)
                oldBefore = boundary
                let sounds = try database.query(
                    """
                    SELECT \(Self.soundColumns) FROM soundTime AS held CROSS JOIN sound ON sound.id = held.id CROSS JOIN soundFile ON soundFile.id = sound.fileID
                    WHERE held.startDate < ?1 AND held.endDate > ?1 AND \(Self.isSoundBefore("?1")) AND sound.endDate > ?1
                    """,
                    [boundary], map: Self.soundRecord
                ).compactMap { $0 }
                for sound in sounds {
                    guard !isEnding else { return pass }
                    await cut(sound, into: &pass.old) { Self.cuts(before: boundary, of: $0) }
                }
                pass.reachedCutoff = try await deleteRows(before: cutoff, into: &pass.old)
            } catch {
                logger.error("Could not delete old recordings: \(String(describing: error))")
                pass.old.note(.recordsNotDeleted)
            }
        }
        guard !isEnding else { return pass }
        if !batch.isEmpty || oldBefore != nil {
            do {
                // A folder that could not be read can hold files of any of them.
                if try await !listUnnamedFiles(for: batch, before: oldBefore) { pass.old.note(.filesNotRemoved) }
            } catch {
                logger.error("Could not list the movies and sounds that no row names: \(String(describing: error))")
                pass.old.note(.filesNotRemoved)
            }
        }
        await finishDeletion(rewriting: batch.isEmpty ? .old : .all, removeEntryVectors: removeEntryVectors, into: &pass.old)
        guard !isEnding else { return pass }
        for request in batch {
            var result = pass.requests[request.id] ?? RecordingsDeletion()
            for problem in pass.old.problems { result.note(problem) }
            guard !isEnding else { return pass }
            note(request, &result)
            pass.requests[request.id] = result
            await finished(.note)
        }
        // The notes wrote after the log was emptied, of the requests alone. They are on the disk
        // only once that is done.
        if !batch.isEmpty {
            var emptied = RecordingsDeletion()
            await emptyLog(into: &emptied)
            for problem in emptied.problems {
                pass.old.note(problem)
                for request in batch { pass.requests[request.id]?.note(problem) }
            }
            if !emptied.isComplete {
                for request in batch { keepUnstoredProblems(pass.requests[request.id]?.problems ?? emptied.problems, ofRequest: request.id) }
            }
        }
        return pass
    }

    /// Ends the deletions under way after their turn, as the app quits. The next opening goes
    /// on with what is left.
    func endDeletions() {
        deletionsEnded = true
    }

    /// A step of deletions, after which tests can end them or change what is stored
    /// (`endDeletions(after:)`).
    enum DeletionStep: Sendable, CaseIterable {
        case clear, chunk, soundWritten, sound, page, oldRows, files, orphans, index, vacuum, log, note
    }

    #if DEBUG || TESTABLE_BUILD
    /// Whether the words of any reading are kept between searches (`ReadingWords`).
    func holdsReadingWords() -> Bool {
        !readingWords.isEmpty
    }

    /// Lets go of the statements prepared so far, such as those of the migrations.
    func forgetPreparedStatements() {
        database.forgetPreparedStatements()
    }

    /// The statements the library has run since `forgetPreparedStatements()`, each with the
    /// plan SQLite chose for it.
    func preparedPlans() -> [(sql: String, plan: Result<[String], any Error>)] {
        database.preparedPlans()
    }

    /// Whether the deletions end after a step, for tests.
    private var endsAfter: (@Sendable (DeletionStep) async -> Bool)?

    /// Calls `end` after each step of deletions, which waits for it, and ends them, as quitting
    /// would, after the first for which it says so. For tests.
    func endDeletions(after end: @escaping @Sendable (DeletionStep) async -> Bool) {
        endsAfter = end
    }
    #endif

    /// Ends a step: the library answers others before the next one.
    private func finished(_ step: DeletionStep) async {
        #if DEBUG || TESTABLE_BUILD
        if await endsAfter?(step) == true { deletionsEnded = true }
        #endif
        await Task.yield()
    }

    /// Notes how a request ended, once every step of the pass is done: it goes when it is done,
    /// else it keeps its problems. A problem the user was told of is not told again while it
    /// stays the same.
    private func note(_ request: DeletionRequest, _ result: inout RecordingsDeletion) {
        do {
            try change {
                if try !database.query("SELECT 1 FROM fileToRemove WHERE deletionID = ? LIMIT 1", [request.id], map: { _ in true }).isEmpty {
                    result.note(.filesNotRemoved)
                }
                let rowsGone = try database.query("SELECT rowsGone FROM deletion WHERE id = ?", [request.id], map: { $0.bool(0) }).first ?? true
                if !rowsGone, result.isComplete { result.note(.recordsNotDeleted) }
                if result.isComplete {
                    try database.run("DELETE FROM deletion WHERE id = ?", request.id)
                } else {
                    try database.run(
                        "UPDATE deletion SET problem = ?1, isTold = (isTold AND problem IS ?1) WHERE id = ?2",
                        result.problems.map(\.rawValue).joined(separator: ","), request.id
                    )
                }
            }
            unstoredProblems[request.id] = nil
        } catch {
            logger.error("Could not note how deletion \(request.id) ended: \(String(describing: error))")
            result.note(.recordsNotDeleted)
            keepUnstoredProblems(result.problems, ofRequest: request.id)
        }
    }

    /// Deletes what was recorded before `cutoff`, a turn of `deleteRows(before:atMost:clearing:)` at a time.
    /// - Returns: Whether the last turn found nothing more: a stop leaves the rest to a later pass.
    @discardableResult
    private func deleteRows(before cutoff: Date, clearing requests: [Int64]? = nil, into result: inout RecordingsDeletion) async throws -> Bool {
        while !isEnding {
            await Task.yield()
            let turn = try deleteRows(before: cutoff, atMost: 10, clearing: requests)
            result.deleted += turn.deleted
            await finished(requests == nil ? .oldRows : .clear)
            guard turn.hasMore else { return true }
        }
        return false
    }

    /// One turn of deleting what was recorded before `cutoff`. A movie is never cut, so the old
    /// recordings go up to the boundary B, the start of the earliest movie that holds the
    /// cutoff (`retentionBoundary(before:)`), and everything from B on stays. A
    /// turn deletes the rows of `count` movies that ended before B at most, then the pictures
    /// before B of the movies that stay, the markers, the sounds, the events, the states and
    /// last the windows that ended by B, 200 rows for each movie at most in all. A record that
    /// held across B is kept from B on: its start moves to B, and a run of typing keeps its
    /// end. A state the system reported from before B goes, as its report does: nothing tells
    /// whether it still held. The files that the rows named are listed, and the stretch before
    /// B is noted deleted, in the same change. The library can be read after each turn, and a
    /// turn done again finds what is left.
    ///
    /// With `requests`, of all recordings, capture is stopped and everything recorded before the
    /// cutoff goes: a movie that capture did not seal, a sound that ended at it, what was said,
    /// every marker and the icons of sites seen before. A run of typing that went on past the
    /// cutoff stays: its text has no time for each key (`isTyping(before:)`). A state that held
    /// across the cutoff is kept from it on, and one that tells of a recording that is left is
    /// kept whole. The last turn notes the requests' rows gone when nothing from before the
    /// cutoff is left.
    /// - Returns: What went, and whether more is left.
    func deleteRows(before cutoff: Date, atMost count: Int, clearing requests: [Int64]? = nil) throws -> (deleted: RecordingsDeletion.Counts, hasMore: Bool) {
        // The movies that capture had not sealed are forgotten once their deletion is committed.
        var cleared: [Int64] = []
        let turn = try change(checkpointIfDue: false) { () throws -> (deleted: RecordingsDeletion.Counts, hasMore: Bool) in
            let isClearing = requests != nil
            recordingChanged()
            // Everything recorded before the click goes for a request; the old recordings go up to B.
            let limit = isClearing ? cutoff : try retentionBoundary(before: cutoff)
            // A movie that holds later frames too stays whole: it is never written again for a deletion.
            let chunks = try database.query(
                """
                SELECT id, relativePath FROM chunk
                WHERE (?4 OR isSealed = 1 OR id IN (SELECT value FROM json_each(?1))) AND startDate < ?2
                    AND NOT EXISTS (SELECT 1 FROM frame WHERE chunkID = chunk.id AND date >= ?2)
                ORDER BY startDate LIMIT ?3
                """,
                [chunksSetAside, limit, count + 1, isClearing]
            ) { ($0.integer(0), $0.text(1)) }
            var deleted = RecordingsDeletion.Counts(chunks: min(chunks.count, count))
            for (id, relativePath) in chunks.prefix(count) {
                try database.run("DELETE FROM frame WHERE chunkID = ?", id)
                deleted.frames += database.changedRowCount
                try database.run("DELETE FROM chunk WHERE id = ?", id)
                try noteRemoval(ofFileAt: location.pathInLibrary(ofChunk: relativePath))
            }
            if isClearing { cleared = chunks.prefix(count).map(\.0) }
            var hasMore = chunks.count > count
            var left = count * 200
            if !hasMore && !isClearing {
                // A movie that began before B and stays shows nothing from before B: those
                // pictures lose their rows, and the file stays as it is.
                try database.run(
                    """
                    DELETE FROM frame WHERE id IN (
                        SELECT frame.id FROM frame INDEXED BY frame_date CROSS JOIN chunk ON chunk.id = frame.chunkID
                        WHERE frame.date < ?1 AND (chunk.isSealed = 1 OR chunk.id IN (SELECT value FROM json_each(?3))) LIMIT ?2
                    )
                    """,
                    limit, left, chunksSetAside
                )
                deleted.frames += database.changedRowCount
                left -= database.changedRowCount
                try database.run("DELETE FROM marker WHERE date < ?", limit)
                deleted.markers = database.changedRowCount
            }
            if !hasMore {
                // A sound that ended at B holds nothing from B on. With the old recordings, a
                // sound that held B was cut at it before, and keeps a little from before it
                // (`soundKeptBeforeMoment`).
                // What was said in a sound goes with it, and counts in the rows of the turn.
                let endedSounds = try database.query("SELECT id FROM sound WHERE startDate < ?1 AND endDate <= ?1 LIMIT ?2", [limit, left]) { $0.integer(0) }
                let said = try Dictionary(uniqueKeysWithValues: database.query(
                    """
                    SELECT json_extract(value, '$.sound'), COUNT(*) FROM span
                    WHERE kind = '\(SpanRecord.speechKind)' AND json_extract(value, '$.sound') IN (SELECT value FROM json_each(?)) GROUP BY 1
                    """,
                    [Self.jsonArray(endedSounds)]
                ) { ($0.integer(0), Int($0.integer(1))) })
                var sounds: [Int64] = []
                for id in endedSounds {
                    let sentences = said[id] ?? 0
                    guard sounds.isEmpty || left > sentences else {
                        left = 0
                        break
                    }
                    sounds.append(id)
                    left -= 1 + sentences
                }
                try deleteSounds(ids: sounds)
                deleted.sounds = sounds.count
                // Events, then the states that ended, then the windows: a window in front tells
                // whose the typing and the selections that name no app are. The span of a window
                // stays while a remaining frame shows that window. With the records of all
                // recordings, a state stays while a recording it tells about is left
                // (`isEvidence`). With the old recordings, a state the system reported from
                // before B goes whole: only its report told that it held.
                try database.run("DELETE FROM event WHERE id IN (SELECT id FROM event WHERE \(Self.isTyping(before: "?1")) LIMIT ?2)", limit, max(left, 0))
                deleted.events = database.changedRowCount
                left -= deleted.events
                let ended = isClearing
                    ? "endDate <= ?1 AND NOT \(Self.isEvidence("old"))"
                    : "(endDate <= ?1 OR \(Self.importedSource)) AND kind != '\(SpanRecord.speechKind)'"
                for windows in [false, true] {
                    try database.run(
                        """
                        DELETE FROM span WHERE id IN (
                            SELECT id FROM span AS old WHERE startDate < ?1 AND \(ended) AND (kind = '\(SpanRecord.windowKind)') = ?3
                                AND NOT EXISTS (SELECT 1 FROM frame WHERE windowSpanID = old.id) LIMIT ?2
                        )
                        """,
                        limit, max(left, 0), windows
                    )
                    deleted.spans += database.changedRowCount
                    left -= database.changedRowCount
                }
                hasMore = left <= 0
            }
            if !hasMore {
                if isClearing {
                    try database.run("DELETE FROM marker WHERE date < ?", cutoff)
                    deleted.markers = database.changedRowCount
                    try database.run("DELETE FROM site WHERE checkedDate < ?", cutoff)
                    // A state still open goes: nothing records while the records are cleared, and
                    // another device may never report its end. One that tells of a recording that
                    // is left stays, and one that held across the cutoff is kept from it on: whole
                    // while a recording from before the cutoff that it tells of is left.
                    try database.run(
                        "DELETE FROM span WHERE id IN (SELECT id FROM span AS old WHERE endDate IS NULL AND startDate < ?1 AND NOT \(Self.isEvidence("old")))",
                        cutoff
                    )
                    deleted.spans += database.changedRowCount
                    try database.run(
                        """
                        UPDATE span SET startDate = ?1 WHERE id IN (
                            SELECT id FROM span AS old WHERE startDate < ?1 AND (endDate IS NULL OR endDate > ?1) AND NOT \(Self.isEvidence("old", before: "?1")))
                        """,
                        cutoff
                    )
                    // The log begins again with no run before, and the states that a pause cut
                    // are gone or begin later.
                    if let checkpoint = try activityCheckpoint(), checkpoint.date < cutoff {
                        try database.run("DELETE FROM property WHERE name = 'activityCheckpoint'")
                    }
                    if let cut = try Self.cutStates(in: database), cut.date < cutoff {
                        try database.run("DELETE FROM property WHERE name = ?", Self.cutStatesProperty)
                    }
                    // The vectors of entries are checked against the entries left, also of entries
                    // that an earlier failure left behind.
                    try noteEntryRemoval()
                    entryRemovalCount += 1
                    progressChanges = nil
                    // What could not be written again keeps all of its time until a later pass, and
                    // so does a sound still being recorded. A sound written again from the cutoff
                    // keeps a little from before it (`isSoundBefore`).
                    try database.run(
                        """
                        UPDATE deletion SET rowsGone = 1 WHERE id IN (SELECT value FROM json_each(?1))
                            AND NOT EXISTS (SELECT 1 FROM frame WHERE date < ?2)
                            AND NOT EXISTS (SELECT 1 FROM sound WHERE \(Self.isSoundBefore("?2")))
                        """,
                        Self.jsonArray(requests ?? []), cutoff
                    )
                } else {
                    // What held across B begins at B. A run of typing keeps its end; its text
                    // has no time for each key. A state left open by the run before is left until
                    // the activity log ends it, which may be before B: a later pass judges it.
                    try database.run(
                        """
                        UPDATE event SET date = ?1, value = json_set(value, '$.duration', MAX(date + COALESCE(json_extract(value, '$.duration'), 0) - ?1, 0))
                        WHERE date < ?1 AND kind = '\(InputEventRecorder.typedTextKind)'
                        """,
                        limit
                    )
                    try database.run(
                        """
                        UPDATE span SET startDate = ?1 WHERE id IN (
                            SELECT id FROM span WHERE startDate < ?1 AND (endDate > ?1 OR (endDate IS NULL AND NOT ?2))
                                AND kind != '\(SpanRecord.speechKind)' AND NOT \(Self.importedSource))
                        """,
                        limit, spansLeftOpen
                    )
                }
            }
            // Noted with the first rows that go: the agents are not told what the rows held.
            if deleted != .zero || !hasMore { try noteDeleted(from: .distantPast, to: limit) }
            if deleted != .zero { try noteOrphanedRows() }
            return (deleted, hasMore)
        }
        waitingChunks.withLock { waiting in
            for id in cleared {
                waiting.chunks[id] = nil
                waiting.setAside.remove(id)
            }
        }
        return turn
    }

    /// The boundary of the old recordings that go before `date`: the start of the earliest
    /// movie that holds the date, or the date when none does. A movie is never cut: one that
    /// began before the boundary and stays loses the rows of its pictures from before it. A
    /// finished sound that holds the boundary is cut at it (`runDeletions`). A sound still being
    /// recorded cannot be cut, so the boundary is no later than its start.
    private func retentionBoundary(before date: Date) throws -> Date {
        // A movie holds the frames of `CapturePipeline.maximumChunkDuration` from its start at
        // most, so one that holds the date has a frame soon after it.
        let movie = try database.query(
            """
            SELECT MIN(chunk.startDate) FROM frame INDEXED BY frame_date CROSS JOIN chunk ON chunk.id = frame.chunkID
            WHERE frame.date >= ?1 AND frame.date < ?1 + ?2 AND chunk.startDate < ?1
            """,
            [date, CapturePipeline.maximumChunkDuration]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
        let boundary = min(date, movie ?? date)
        let recording = try database.query(
            """
            SELECT MIN(sound.startDate) FROM soundTime AS held CROSS JOIN sound ON sound.id = held.id
            WHERE held.startDate < ?1 AND held.endDate > ?1 AND sound.startDate < ?1 AND sound.endDate IS NULL
            """,
            [boundary]
        ) { $0.isNull(0) ? nil : $0.date(0) }.first ?? nil
        return min(boundary, recording ?? boundary)
    }

    /// The SQL that holds when a row of `event` happened before the date `moment`: a run of
    /// typing, whose text has no time for each key, ends before it too, so that nothing typed
    /// after it goes. It is kept whole rather than divided.
    private static func isTyping(before moment: String) -> String {
        """
        (event.date < \(moment) AND (event.kind != '\(InputEventRecorder.typedTextKind)'
            OR event.date + COALESCE(json_extract(event.value, '$.duration'), 0) < \(moment)))
        """
    }

    /// The seconds before a moment that a sound written again from it can keep: its cut ends
    /// two packets before the moment, so that the first packet kept, which begins a packet or
    /// more after the cut (`SoundFileCut.keeps`), begins before the moment and nothing after
    /// the moment is lost.
    static let soundKeptBeforeMoment = Double(2 * SoundFileCut.packetLength) / Double(SoundTrack.sampleRate)

    /// The SQL that holds when a row of `sound` holds sound from before the date `moment` that a
    /// deletion until the moment takes: it begins earlier than `soundKeptBeforeMoment` before
    /// it. A sound still being recorded counts.
    private static func isSoundBefore(_ moment: String) -> String {
        "sound.startDate < \(moment) - \(soundKeptBeforeMoment)"
    }

    /// What is left of deletions once their rows are gone, a turn each: the files that no row
    /// names, the text and pictures that nothing shows, the words in the word index, the vectors
    /// of entries that are gone, the free pages of the database and the log of writes.
    private func finishDeletion(
        rewriting rewrites: WordIndexRewrites, removeEntryVectors: @Sendable () async throws -> Void, into result: inout RecordingsDeletion
    ) async {
        var last = ""
        justListed = []
        do {
            while !isEnding, try removeListedFiles(after: &last) {
                await finished(.files)
            }
            await finished(.files)
        } catch {
            logger.error("Could not remove the files of deleted recordings: \(String(describing: error))")
            result.note(.filesNotRemoved)
        }
        guard !isEnding else { return }
        if let problem = await deleteOrphanedRowsIfNoted() { result.note(problem) }
        await finished(.orphans)
        guard !isEnding else { return }
        do {
            try await indexAfterDeletion(self, rewrites)
            guard !isEnding else { return }
            do {
                try await removeEntryVectors()
            } catch {
                logger.error("Could not take deleted entries out of the vectors: \(String(describing: error))")
                throw error
            }
            await finished(.index)
        } catch {
            // The word index has logged why it could not update or merge, or why it gave up;
            // the deletion only notes that the indexes are not done.
            result.note(.searchIndexNotUpdated)
        }
        do {
            // secure_delete already zeroed the deleted content. An incremental vacuum needs no
            // second copy of the database on a disk that may be full. Each turn is a change of
            // its own, so that what the recorders gathered is committed before it.
            while !isEnding, try change(checkpointIfDue: false, {
                guard try database.query("PRAGMA freelist_count", map: { $0.integer(0) }).first ?? 0 > 0 else { return false }
                try database.execute("PRAGMA incremental_vacuum(1000)")
                return true
            }) {
                await finished(.vacuum)
            }
            await finished(.vacuum)
        } catch {
            logger.error("Could not give back the space of deleted recordings: \(String(describing: error))")
            result.note(.spaceNotReclaimed)
        }
        await emptyLog(into: &result)
    }

    /// The last step of deletions. A deletion writes zeros over its rows in the file, but the
    /// log of writes holds the pages as they were written before, with what was deleted. A
    /// reader that holds the log is not a problem: once it leaves, SQLite writes over the log,
    /// and an opening empties it too.
    private func emptyLog(into result: inout RecordingsDeletion) async {
        guard !isEnding else { return }
        do {
            try commit(checkpointIfDue: false)
            if try !database.checkpoint(.truncate) { logger.notice("The log of writes is being read and was not emptied after a deletion") }
        } catch {
            logger.error("Could not empty the log of writes after a deletion: \(String(describing: error))")
            result.note(.spaceNotReclaimed)
        }
        await finished(.log)
    }

    /// Lists a file that no row names any more, to be removed from the disk once the change
    /// that stops naming it is committed and on the disk, under the request that is running.
    private func noteRemoval(ofFileAt path: String) throws {
        try database.run("INSERT OR REPLACE INTO fileToRemove (path, deletionID) VALUES (?, ?)", path, runningDeletion)
        removalsNoted = true
        justListed.append(path)
    }

    /// Lists to remove the movies and sounds of the library's own names that no row names and
    /// that a deletion asked for takes, as one that a row named would go. Such a file is kept
    /// by the opening, since a database put back from a backup alone does not name the files
    /// recorded after it, but a deletion the person asked for leaves none of what it covers.
    /// It has no rows that say what it holds, so its time is that of its folders and its dates
    /// (`RecordingFileRemoval.UnnamedFile`): Delete All takes every one from before its moment,
    /// a stretch every one that may reach into it (`latestInStretch`), since a file with no rows
    /// cannot be cut,
    /// and the old recordings every one that ends before `boundary`. What a file holds of an
    /// app cannot be known, so a deletion of apps takes only those that the user chose to delete
    /// with them, which its request listed (`requestDeletion(ofApps:at:takingUnnamedFiles:)`).
    /// - Returns: Whether every folder could be read.
    private func listUnnamedFiles(for batch: [DeletionRequest], before boundary: Date?) async throws -> Bool {
        var (unnamed, isWhole) = try unnamedFiles()
        guard !unnamed.isEmpty else { return isWhole }
        // A stretch takes a file by how long it can run from its day: a movie no longer than
        // capture keeps one open, a sound as long as it reads.
        if batch.contains(where: { $0.start != nil && $0.apps == nil }) {
            let sounds = location.soundsDirectory.lastPathComponent + "/"
            for index in unnamed.indices where unnamed[index].day != nil {
                let path = unnamed[index].path
                unnamed[index].longest = path.hasPrefix(sounds)
                    ? try? await SoundFileReader.duration(of: location.directory.appending(path: path))
                    : CapturePipeline.maximumChunkDuration
            }
        }
        var listed: [(path: String, deletion: Int64?)] = [], kept = 0
        for file in unnamed {
            let request = batch.first { request in
                if request.clears { return file.earliest < request.moment }
                guard let start = request.start, request.apps == nil else { return false }
                return file.earliest < request.moment && file.latestInStretch > start
            }
            if let request {
                listed.append((file.path, request.id))
            } else if let boundary, file.latest < boundary {
                listed.append((file.path, nil))
            } else {
                kept += 1
            }
        }
        if kept > 0, batch.contains(where: { $0.apps != nil }) {
            logger.notice("Kept \(kept) movies and sounds that no row names: what they hold of the apps cannot be known")
        }
        guard !listed.isEmpty else { return isWhole }
        let running = runningDeletion
        defer { runningDeletion = running }
        try change {
            for (path, deletion) in listed {
                runningDeletion = deletion
                try noteRemoval(ofFileAt: path)
            }
        }
        return isWhole
    }

    /// The paths of every movie and sound that a row names.
    private static func namedFiles(in database: SQLiteDatabase, at location: LibraryLocation) throws -> [String] {
        try database.query("SELECT relativePath FROM chunk") { location.pathInLibrary(ofChunk: $0.text(0)) }
            + database.query("SELECT relativePath FROM soundFile") { location.pathInLibrary(ofSound: $0.text(0)) }
    }

    /// Removes, after a step that stopped naming files, the files it listed. What stays is
    /// removed by the sweep of the next pass (`removeListedFiles(after:)`).
    private func removeJustListed() {
        let paths = justListed
        justListed = []
        do {
            try removeListed(try database.query(
                "SELECT path FROM fileToRemove WHERE path IN (SELECT value FROM json_each(?))",
                [String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)], map: { $0.text(0) }
            ))
        } catch {
            logger.error("Could not remove the files that no row names: \(String(describing: error))")
        }
    }

    /// Removes the listed files after `last` in the order of their paths, 200 at most.
    /// - Returns: Whether more are listed after the last one looked at, which `last` is then.
    private func removeListedFiles(after last: inout String) throws -> Bool {
        let count = 200
        let listed = try database.query("SELECT path FROM fileToRemove WHERE path > ? ORDER BY path LIMIT ?", [last, count]) { $0.text(0) }
        try removeListed(listed)
        last = listed.last ?? last
        return listed.count == count
    }

    /// Commits, puts the commits that stopped naming files on the disk, then removes the listed
    /// files at `paths` that no row names. A file being written stays listed until a row names
    /// it. A file that a row names is not removed, and goes from the list: the deletion of that
    /// row lists it again.
    private func removeListed(_ paths: [String]) throws {
        guard !paths.isEmpty else { return }
        guard !isClosed else { throw LibraryClosedError() }
        try commit(checkpointIfDue: false)
        try makeRemovalsDurable()
        let chunks = location.chunksDirectory.lastPathComponent + "/", sounds = location.soundsDirectory.lastPathComponent + "/"
        var named: [String] = [], unnamed: [String] = []
        for path in paths where !filesBeingWritten.contains(path) {
            let table = path.hasPrefix(chunks) ? "chunk" : path.hasPrefix(sounds) ? "soundFile" : nil
            if let table, try !database.query(
                "SELECT 1 FROM \(table) WHERE relativePath = ? COLLATE NOCASE", [String(path.dropFirst(table == "chunk" ? chunks.count : sounds.count))],
                map: { _ in true }
            ).isEmpty {
                named.append(path)
            } else {
                unnamed.append(path)
            }
        }
        let gone = named + RecordingFileRemoval(location: location).remove(unnamed)
        if !gone.isEmpty {
            try change {
                for path in gone { try database.run("DELETE FROM fileToRemove WHERE path = ?", path) }
            }
        }
    }

    /// Puts on the disk the commits that stopped naming files, so that the files can go: a loss
    /// of power cannot bring back rows that name them. A commit leaves the log of writes to the
    /// system's cache (`synchronous = NORMAL`), so the log is flushed to the disk itself, as
    /// `synchronous = FULL` with `fullfsync` would. When that fails, no file goes, and the next
    /// removal tries again.
    private func makeRemovalsDurable() throws {
        guard removalsNoted else { return }
        try flushLogOfWrites()
        removalsNoted = false
    }

    /// Puts the log of writes, and so every commit so far, on the disk itself.
    private func flushLogOfWrites() throws {
        let log = Darwin.open(location.databaseURL.path + "-wal", O_RDONLY)
        guard log >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(log) }
        guard fcntl(log, F_FULLFSYNC) == 0 || fsync(log) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Puts on the disk the commit of the row of a movie or sound that is made next. A file
    /// that no row names is kept (a database put back from a backup alone names fewer files
    /// than the folders hold), so a loss of power must not leave the file without its row.
    /// When that fails the file is made all the same: what it records matters more.
    private func makeRowOfNewFileDurable() {
        do { try flushLogOfWrites() } catch {
            logger.error("Could not put the row of a new file on the disk: \(String(describing: error))")
        }
    }

    /// Whether the library holds anything that deleting the apps' recordings would delete, or
    /// can hold it, while the identifiers of an app are not all known.
    /// - Parameter bundleIDs: The apps, in any letter case.
    func holdsRecordings(ofApps bundleIDs: Set<String>) throws -> Bool {
        let (apps, isResolved) = try identifiers(ofApps: bundleIDs)
        return try !isResolved || holdsRecordings(ofApps: apps, before: .distantFuture)
    }

    /// Whether anything is left that deleting what was recorded of the apps before `moment`
    /// deletes.
    private func holdsRecordings(ofApps apps: String, before moment: Date) throws -> Bool {
        try database.query(
            """
            SELECT EXISTS (\(Self.frames(showingApps: "?1", before: "?2")))
                OR EXISTS (SELECT 1 FROM span WHERE startDate < ?2 AND \(Self.isSpan(ofApps: "?1")))
                OR EXISTS (SELECT 1 FROM event WHERE \(Self.isTyping(before: "?2")) AND \(Self.isEvent(ofApps: "?1")))
                OR EXISTS (SELECT 1 FROM sound WHERE \(Self.isSoundBefore("?2"))
                    AND (\(Self.isSoundOfApps("?1")) OR \(Self.isMicrophone(heardByApps: "?1", before: "(?2 - \(Self.soundKeptBeforeMoment))"))))
            """,
            [apps, moment]
        ) { $0.bool(0) }.first ?? false
    }

    /// Every identifier the system gives the apps under, in lower case, as a JSON array, and
    /// whether these are all: an app that has not answered yet can have more.
    private func identifiers(ofApps bundleIDs: Set<String>) throws -> (json: String, isResolved: Bool) {
        let apps = ExcludedApps(bundleIDs, counterparts: counterparts.counterparts(of:))
        return (String(decoding: try JSONEncoder().encode(apps.identifiers.sorted()), as: UTF8.self), apps.isResolved)
    }

    /// Deletes what was recorded of a request's apps before its moment, a turn at a time: the
    /// frames that show one of them (taken while a window of one was on the frame's display, in
    /// front or behind), with their pixels, text and pictures, a movie a turn; the apps' tracks
    /// of sound, and what the microphones recorded while one of them used a microphone, a sound
    /// a turn; then what was typed and clicked in them and their other events and states, a
    /// page of rows a turn; the apps' windows last, once no frame that shows them is left. What
    /// held across the moment is kept from it on: a sound or state is cut there. Frames of other
    /// displays taken while one of them was in front stay, no longer of its window, with their
    /// text in no document. An input record or a selection that names no app (stored before
    /// records named one) goes when it falls in a stretch when one of the apps was in front.
    /// Sound recorded before each app had a track of its own is one mix of every app and cannot
    /// be deleted in part, so it stays, and so do the stretches in which the apps played sound
    /// or used a microphone, which playback silences them by. A movie or sound still being
    /// written stays until it is finished. The last change notes the request's rows gone when
    /// none of them is left. While macOS has not said what else one of the apps is known as, the
    /// request is not done: what is recorded under the identifiers known goes, and the request
    /// runs again once the rest are.
    ///
    /// Each movie that holds such frames is written again without them, in a new file
    /// (`ChunkRewrite`), and its rows are changed in one commit with the new file named and the
    /// old one listed to remove. Capture goes on meanwhile: a movie is checked again at the
    /// commit, and written again from the start when it changed.
    private func deleteRows(of request: DeletionRequest, mayDeleteRecordsOfApps: Bool, into result: inout RecordingsDeletion) async {
        guard let chosen = request.apps else { return }
        runningDeletion = request.id
        defer { runningDeletion = nil }
        let moment = request.moment
        do {
            guard mayDeleteRecordsOfApps, !spansLeftOpen else {
                result.note(.recordsNotDeleted)
                return
            }
            let (apps, isResolved) = try identifiers(ofApps: Set(JSONDecoder().decode([String].self, from: Data(chosen.utf8))))
            if !isResolved { result.note(.appsNotIdentified) }
            let chunkIDs = try database.query(
                "SELECT DISTINCT chunkID FROM (\(Self.frames(showingApps: "?1", before: "?2"))) ORDER BY chunkID", [apps, moment]
            ) { $0.integer(0) }
            for id in chunkIDs {
                guard !isEnding else { return }
                await deleteFrames(ofApps: apps, before: moment, inChunk: id, into: &result)
                await Task.yield()
            }
            let sounds = try database.query(
                """
                SELECT \(Self.soundColumns) FROM \(Self.soundJoin)
                WHERE \(Self.isSoundBefore("?2"))
                    AND (\(Self.isSoundOfApps("?1")) OR \(Self.isMicrophone(heardByApps: "?1", before: "(?2 - \(Self.soundKeptBeforeMoment))")))
                """,
                [apps, moment], map: Self.soundRecord
            ).compactMap { $0 }
            for sound in sounds {
                guard !isEnding else { return }
                if sound.track == .microphone {
                    await cut(sound, into: &result) { Self.cuts(try self.microphoneCuts(of: $0, apps: apps, until: moment), of: $0, keepingAfter: moment) }
                } else if let end = sound.endDate, end <= moment {
                    do {
                        try change { try deleteSounds(ids: [sound.id]) }
                        result.deleted.sounds += 1
                        removeJustListed()
                        await finished(.sound)
                    } catch {
                        logger.error("Could not delete sound \(sound.id) of excluded apps: \(String(describing: error))")
                        result.note(.recordsNotDeleted)
                    }
                } else {
                    await cut(sound, into: &result) { Self.cuts(before: moment, of: $0) }
                }
                await Task.yield()
            }
            guard !isEnding else { return }
            result.deleted += try await deleteRecords(ofApps: apps, before: moment)
            try change {
                if try isResolved && !holdsRecordings(ofApps: apps, before: moment) {
                    try database.run("UPDATE deletion SET rowsGone = 1 WHERE id = ?", request.id)
                } else if result.isComplete {
                    result.note(.recordsNotDeleted)
                }
            }
        } catch {
            guard !isEnding else { return }
            logger.error("Could not delete the recordings of excluded apps: \(String(describing: error))")
            result.note(.recordsNotDeleted)
        }
    }

    /// Deletes what was recorded from `start` up to a request's moment, while the recorders go
    /// on, and nothing of what was recorded outside: the frames with their pixels, a movie a
    /// turn; that part of the sounds, a sound a turn; then the markers, the events and the
    /// states, a page of rows a turn. A state that held across an edge is kept outside the
    /// stretch, in two parts when it held on both sides. One that another device or the system
    /// reported inside goes whole: only that report told of it. A run of typing that meets the
    /// stretch goes whole, as its text has no time for each key. What the log says of recording
    /// itself, such as that it was paused or that a source was off, stays: the importer goes by it.
    ///
    /// The log then says that the stretch was deleted, as it says that nothing was recorded
    /// while recording was paused, so no picture from before stands for the time in it. While a
    /// movie or a sound of the stretch is left, being written or not readable, the windows and
    /// the uses of sound that tell whose it is stay too, and the request is not done.
    private func deleteStretch(from start: Date, of request: DeletionRequest, mayDeleteRecords: Bool, into result: inout RecordingsDeletion) async {
        runningDeletion = request.id
        defer { runningDeletion = nil }
        let end = request.moment
        do {
            guard mayDeleteRecords, !spansLeftOpen else {
                result.note(.recordsNotDeleted)
                return
            }
            let chunkIDs = try database.query(
                "SELECT DISTINCT chunkID FROM frame WHERE date >= ? AND date < ? ORDER BY chunkID", [start, end]
            ) { $0.integer(0) }
            for id in chunkIDs {
                guard !isEnding else { return }
                await deleteFrames(ofApps: nil, since: start, before: end, inChunk: id, into: &result)
                await Task.yield()
            }
            for sound in try sounds(ofStretchFrom: start, to: end) {
                guard !isEnding else { return }
                if let last = sound.endDate, sound.startDate >= start, last <= end {
                    try change { try deleteSounds(ids: [sound.id]) }
                    result.deleted.sounds += 1
                    removeJustListed()
                    await finished(.sound)
                } else {
                    await cut(sound, into: &result) { sound in
                        Self.cuts([max(Self.sample(start, of: sound), 0)..<max(Self.sample(end, of: sound), 0)], of: sound, keepingAfter: end)
                    }
                }
                await Task.yield()
            }
            while !isEnding {
                let turn = try deleteRecords(ofStretchFrom: start, to: end, atMost: Self.rowsPerTurn, request: request.id)
                result.deleted += turn.deleted
                await finished(.page)
                guard turn.hasMore else {
                    if turn.isLeft, result.isComplete { result.note(.recordsNotDeleted) }
                    break
                }
                await Task.yield()
            }
        } catch {
            guard !isEnding else { return }
            logger.error("Could not delete a stretch of time: \(String(describing: error))")
            result.note(.recordsNotDeleted)
        }
    }

    /// The sounds that hold sound of a stretch that a deletion takes: beside a cut a sound can
    /// keep `soundKeptBeforeMoment` before the end.
    private func sounds(ofStretchFrom start: Date, to end: Date) throws -> [SoundRecord] {
        try database.query(
            """
            SELECT \(Self.soundColumns) FROM soundTime AS held CROSS JOIN sound ON sound.id = held.id CROSS JOIN soundFile ON soundFile.id = sound.fileID
            WHERE held.startDate < ?2 AND held.endDate > ?1 AND \(Self.isSoundBefore("?2"))
                AND (sound.endDate IS NULL OR sound.endDate > ?1 + 0.001) ORDER BY sound.startDate, sound.id
            """,
            [start, end], map: Self.soundRecord
        ).compactMap { $0 }
    }

    /// One turn of deleting the records of a stretch, `count` rows of each kind at most. The
    /// last notes the stretch deleted and, when nothing of it is left, the request's rows gone.
    private func deleteRecords(
        ofStretchFrom start: Date, to end: Date, atMost count: Int, request: Int64
    ) throws -> (deleted: RecordingsDeletion.Counts, hasMore: Bool, isLeft: Bool) {
        importRevision.invalidate()
        return try change(checkpointIfDue: false) {
            recordingChanged()
            permittedRows.recordsWereDeleted()
            var deleted = RecordingsDeletion.Counts()
            let holdsFrames = try !database.query("SELECT 1 FROM frame WHERE date >= ? AND date < ? LIMIT 1", [start, end]) { _ in true }.isEmpty
            let holdsSounds = try !sounds(ofStretchFrom: start, to: end).isEmpty
            // The windows say which apps the frames that are left show, and the uses of sound
            // whose sound the sounds hold.
            var kept = [SpanRecord.speechKind]
            if holdsFrames { kept.append(SpanRecord.windowKind) }
            if holdsSounds { kept += [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind] }

            try database.run("DELETE FROM marker WHERE date >= ? AND date < ?", start, end)
            deleted.markers = database.changedRowCount
            try database.run(
                """
                DELETE FROM event WHERE id IN (
                    SELECT id FROM event WHERE date >= ?1 - 86400 AND date < ?2 AND (date >= ?1 OR (
                        kind = '\(InputEventRecorder.typedTextKind)' AND date + COALESCE(json_extract(value, '$.duration'), 0) > ?1
                    )) LIMIT ?3
                )
                """, start, end, count
            )
            deleted.events = database.changedRowCount

            let met = try database.query(
                """
                SELECT span.id, span.startDate, span.endDate, span.resolution, \(Self.importedSource)
                FROM spanTime CROSS JOIN span ON span.id = spanTime.id
                WHERE spanTime.startDate <= ?2 AND spanTime.endDate >= ?1 AND span.startDate < ?2
                    AND (span.startDate >= ?1 OR span.endDate IS NULL OR span.endDate > ?1)
                    AND span.kind NOT IN (SELECT value FROM json_each(?3))
                    AND NOT (span.kind = '\(SpanRecord.unavailableKind)' AND span.identifier IS '\(ActivityRecorder.logIdentifier)')
                    AND NOT (\(Self.importBoundary)) LIMIT ?4
                """, [start, end, StateReading.encoded(kept), count]
            ) {
                (id: $0.integer(0), start: $0.date(1), end: $0.isNull(2) ? nil : $0.date(2) as Date?, resolution: $0.double(3), isImported: $0.bool(4))
            }
            // The number of a deleted row can be used again at once, so none is acted on twice.
            var gone = Set<Int64>()
            for span in met where !gone.contains(span.id) {
                let goesOn = span.end.map { $0 > end } ?? true
                // One report can have several parts: a pause or a deletion took what lay between.
                var isPartOfEarlierReport = false
                if span.isImported, span.start >= start {
                    let parts = try database.query(
                        """
                        SELECT DISTINCT part.id, part.startDate FROM importOrigin AS own
                        JOIN importOrigin AS other ON other.segmentID = own.segmentID AND other.offset = own.offset
                        JOIN span AS part ON part.id = other.spanID WHERE own.spanID = ?
                        """, [span.id]
                    ) { (id: $0.integer(0), start: $0.date(1)) }
                    isPartOfEarlierReport = parts.contains { $0.start < start }
                    if !isPartOfEarlierReport {
                        // The report itself goes, and with it all that only it told of.
                        for part in parts where part.id != span.id {
                            try database.run("DELETE FROM span WHERE id = ?", part.id)
                            gone.insert(part.id)
                            deleted.spans += database.changedRowCount
                        }
                    }
                }
                if span.start < start {
                    if goesOn {
                        // The recorder and the importer know a state that still holds by its
                        // number, so that stays with the later part.
                        try copySpan(span.id, endingAt: start)
                        try database.run("UPDATE span SET startDate = ? WHERE id = ?", end, span.id)
                    } else {
                        // The start is as uncertain as before. An estimated end is not kept.
                        try database.run(
                            "UPDATE span SET endDate = ?, resolution = ? WHERE id = ?", start, span.isImported ? 0 : span.resolution, span.id
                        )
                    }
                } else if goesOn, !span.isImported || isPartOfEarlierReport {
                    try database.run("UPDATE span SET startDate = ? WHERE id = ?", end, span.id)
                } else if try !database.query("SELECT 1 FROM frame WHERE windowSpanID = ? LIMIT 1", [span.id], map: { _ in true }).isEmpty {
                    // The frame of the very end shows a window that ended there.
                    try database.run("UPDATE span SET startDate = ?1, endDate = ?1 WHERE id = ?2", end, span.id)
                } else {
                    try database.run("DELETE FROM span WHERE id = ?", span.id)
                    deleted.spans += 1
                }
            }
            if deleted != .zero || !met.isEmpty { try noteOrphanedRows() }
            guard deleted.events < count, met.count < count else { return (deleted, true, false) }

            if kept.count == 1 {
                try noteStretchDeleted(from: start, to: end)
                // The icon of a site tells that the site was visited.
                try database.run(
                    """
                    DELETE FROM site WHERE host NOT IN (
                        SELECT host FROM (
                            SELECT DISTINCT \(WindowCondition.hostFunction)(json_extract(value, '$.url')) AS host FROM span
                            WHERE kind = '\(SpanRecord.windowKind)' AND json_extract(value, '$.url') IS NOT NULL
                        ) WHERE host IS NOT NULL
                    )
                    """
                )
                try database.run("UPDATE deletion SET rowsGone = 1 WHERE id = ?", request)
            }
            // What the system reports later of the stretch does not come back.
            try noteDeleted(from: start, to: end)
            try noteEntryRemoval()
            entryRemovalCount += 1
            progressChanges = nil
            return (deleted, false, kept.count > 1)
        }
    }

    /// Keeps the part of a span up to `end` as a span of its own, with the frames that show the
    /// window then and all the records that reported it.
    private func copySpan(_ id: Int64, endingAt end: Date) throws {
        let copy = try database.query(
            """
            INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
            SELECT kind, deviceID, startDate, ?, CASE WHEN \(Self.importedSource) THEN 0 ELSE resolution END, identifier, value, source, ?
            FROM span WHERE id = ?
            RETURNING id
            """, [end, UUID.timeOrdered(), id]
        ) { $0.integer(0) }.first
        guard let copy else { return }
        try database.run("UPDATE frame SET windowSpanID = ? WHERE windowSpanID = ? AND date < ?", copy, id, end)
        try database.run(
            """
            INSERT INTO importOrigin (segmentID, offset, length, spanID, part)
            SELECT segmentID, offset, length, ?, (
                SELECT MAX(part) + 1 FROM importOrigin AS piece WHERE piece.segmentID = origin.segmentID AND piece.offset = origin.offset
            ) FROM importOrigin AS origin WHERE spanID = ?
            """, copy, id
        )
    }

    /// Says in the log of the Mac that recorded there that the recordings of a stretch were deleted.
    private func noteStretchDeleted(from start: Date, to end: Date) throws {
        guard let device = try database.query(
            """
            SELECT COALESCE(
                (SELECT deviceID FROM span WHERE \(Self.isFrontWindow) AND startDate <= ?1 ORDER BY startDate DESC LIMIT 1),
                (SELECT id FROM device WHERE identifier IS NOT NULL ORDER BY id LIMIT 1)
            )
            """, [end], map: { $0.optionalInteger(0) }
        ).first ?? nil else { return }
        try database.run(
            """
            INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
            VALUES (?, ?, ?, ?, 0, ?, ?, ?, ?)
            """,
            SpanRecord.unavailableKind, device, start, end, ActivityRecorder.logIdentifier,
            StateReading.encoded(["reason": ActivityRecorder.deletedReason]), ActivityRecorder.sourceName, UUID.timeOrdered()
        )
    }

    /// Clears what was recorded before `moment` for requests for all recordings, while nothing
    /// records. Each movie and sound that holds time on both sides of the moment is written again
    /// first with the time after it alone, a turn each, and the rest goes a turn of
    /// `deleteRows(before:atMost:clearing:)` at a time. Each turn finds what is left, so a
    /// request cut off goes on where it was.
    private func clear(before moment: Date, requests: [Int64]) async -> RecordingsDeletion {
        runningDeletion = requests.last
        defer { runningDeletion = nil }
        var result = RecordingsDeletion()
        // Until the activity log has ended the states of the run before, they tell of every later
        // recording, and nothing says which of them stay true.
        guard !spansLeftOpen else {
            result.note(.notDeleted)
            return result
        }
        do {
            let chunks = try database.query(
                """
                SELECT DISTINCT later.chunkID FROM frame AS later
                WHERE later.date >= ?1 AND EXISTS (SELECT 1 FROM frame WHERE frame.chunkID = later.chunkID AND frame.date < ?1)
                """,
                [moment]
            ) { $0.integer(0) }
            for id in chunks {
                guard !isEnding else { return result }
                await deleteFrames(ofApps: nil, before: moment, inChunk: id, into: &result)
            }
            // The sounds that cross the moment, found by time, however many sounds are before it.
            let sounds = try database.query(
                """
                SELECT \(Self.soundColumns) FROM soundTime AS held CROSS JOIN sound ON sound.id = held.id CROSS JOIN soundFile ON soundFile.id = sound.fileID
                WHERE held.startDate < ?1 AND held.endDate > ?1 AND \(Self.isSoundBefore("?1")) AND (sound.endDate IS NULL OR sound.endDate > ?1)
                """,
                [moment], map: Self.soundRecord
            ).compactMap { $0 }
            for sound in sounds {
                guard !isEnding else { return result }
                await cut(sound, into: &result) { Self.cuts(before: moment, of: $0) }
            }
            try await deleteRows(before: moment, clearing: requests, into: &result)
        } catch {
            logger.error("Could not delete all recordings: \(String(describing: error))")
            result.note(result.deleted == .zero ? .notDeleted : .recordsNotDeleted)
        }
        return result
    }

    /// Deletes the apps' activity records from before `moment`, a page of rows a turn: first
    /// what is told by the apps' windows in front, then the other states, then the windows once
    /// no frame from before the moment shows them. A state that held across the moment is kept
    /// from it on, also one that still holds: the log only ever ends it. An open state that
    /// another device reported goes whole.
    private func deleteRecords(ofApps apps: String, before moment: Date) async throws -> RecordingsDeletion.Counts {
        importRevision.invalidate()
        var deleted = RecordingsDeletion.Counts()
        // A frame of another display than the app's window, taken while that window was in
        // front, shows other apps. It points to no window from now on, as a frame taken while an
        // excluded app is in front does, and its text is in no document.
        _ = try await inPages(of: "frame") { after, through in
            let detached = try database.query(
                """
                SELECT frame.id, frame.readingID FROM frame CROSS JOIN span AS window ON window.id = frame.windowSpanID
                    CROSS JOIN chunk ON chunk.id = frame.chunkID
                WHERE frame.id > ?3 AND frame.id <= ?4 AND frame.date < ?2
                    AND \(Self.isWindow(ofApps: "?1", span: "window")) AND NOT \(Self.isOnDisplay("chunk.displayID", window: "window"))
                """,
                [apps, moment, after, through]
            ) { ($0.integer(0), $0.optionalInteger(1)) }
            var inNoDocument: [Int64: Int64] = [:]
            for (frameID, readingID) in detached {
                var moved: Int64?
                if let readingID {
                    if let known = inNoDocument[readingID] {
                        moved = known
                    } else {
                        let id = try Self.reading(readingID, under: nil, in: database, hashes: hashes)
                        try Self.makeEntries(ofReading: id, in: database)
                        inNoDocument[readingID] = id
                        moved = id
                    }
                }
                try database.run("UPDATE frame SET windowSpanID = NULL, readingID = ? WHERE id = ?", moved, frameID)
            }
            if !detached.isEmpty { permittedRows.recordsWereDeleted() }
            return detached.count
        }
        // What names no app is told by the apps' windows in front, so it goes before them.
        deleted.events = try await inPages(of: "event") { after, through in
            try database.run(
                "DELETE FROM event WHERE id > ?3 AND id <= ?4 AND \(Self.isTyping(before: "?2")) AND \(Self.isEvent(ofApps: "?1"))", apps, moment, after, through
            )
            if database.changedRowCount > 0 { permittedRows.recordsWereDeleted() }
            return database.changedRowCount
        }
        // A marker goes with the moments it marked.
        deleted.markers = try change {
            try database.run("DELETE FROM marker WHERE date < ?2 AND \(Self.isMarker(ofApps: "?1"))", apps, moment)
            if database.changedRowCount > 0 { permittedRows.recordsWereDeleted() }
            return database.changedRowCount
        }
        /// Deletes the spans that `condition` chooses that ended by the moment, and cuts at it those that held across it.
        func deleteSpans(_ condition: String) async throws -> Int {
            try await inPages(of: "span") { after, through in
                let chosen = "id > ?3 AND id <= ?4 AND startDate < ?2 AND \(condition)"
                // An open state that another device reported goes: its end may never come.
                try database.run(
                    "DELETE FROM span WHERE \(chosen) AND (endDate <= ?2 OR (endDate IS NULL AND \(Self.importedSource)))", apps, moment, after, through
                )
                let gone = database.changedRowCount
                try database.run("UPDATE span SET startDate = ?2 WHERE \(chosen) AND (endDate IS NULL OR endDate > ?2)", apps, moment, after, through)
                if gone > 0 || database.changedRowCount > 0 { permittedRows.recordsWereDeleted() }
                return gone
            }
        }
        deleted.spans = try await deleteSpans("kind != '\(SpanRecord.windowKind)' AND \(Self.isSpan(ofApps: "?1"))")
        // A window stays while a frame from before the moment shows it, by the rule that chose
        // the frames: a window behind the one in front, in a frame that stays, still tells that
        // the frame shows the app.
        deleted.spans += try await deleteSpans(
            """
            \(Self.isWindow(ofApps: "?1", span: "span"))
                AND NOT EXISTS (SELECT 1 FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID WHERE \(Self.shows("span", before: "?2", byTime: false)))
                AND NOT EXISTS (SELECT 1 FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID WHERE \(Self.shows("span", before: "?2", byTime: true)))
            """
        )
        return deleted
    }

    /// Runs `body` on each page of the rows of `table` by their numbers, `rowsPerTurn` rows a
    /// page, in a change and a turn of its own each, and notes in the change that text and
    /// pictures may be left that nothing shows when it changed any. `body` gets the number after
    /// which and the number up to which the page lies, and returns how many rows it changed.
    /// - Returns: How many rows the pages changed.
    private func inPages(of table: String, _ body: (_ after: Int64, _ through: Int64) throws -> Int) async throws -> Int {
        var after: Int64 = 0, changed = 0
        while true {
            await Task.yield()
            guard !isEnding else { throw LibraryClosedError() }
            guard let through = try database.query(
                "SELECT MAX(id) FROM (SELECT id FROM \(table) WHERE id > ? ORDER BY id LIMIT ?)", [after, Self.rowsPerTurn], map: { $0.optionalInteger(0) }
            ).first ?? nil else { return changed }
            changed += try change {
                let count = try body(after, through)
                if count > 0 {
                    recordingChanged()
                    try noteOrphanedRows()
                }
                return count
            }
            after = through
            await finished(.page)
        }
    }

    /// How many rows a page of `inPages(of:_:)` holds.
    private static let rowsPerTurn = 2_000

    /// Deletes, a page of rows a turn, the text that nothing shows any more: of the readings,
    /// and then the pictures, artwork and looks of apps, when a deletion noted that it may have
    /// left some (`noteOrphanedRows()`), and the vectors of the pictures that are gone; and of
    /// the entries and passages, every pass, also of a failure that noted nothing.
    private func deleteOrphanedRowsIfNoted() async -> RecordingsDeletion.Problem? {
        do {
            let isNoted = try !database.query("SELECT 1 FROM property WHERE name = ?", [Self.orphanedRowsProperty], map: { _ in true }).isEmpty
            if isNoted {
                _ = try await inPages(of: "reading") { after, through in
                    try deleteOrphanedText(replacing: Set(try database.query("SELECT id FROM reading WHERE id > ? AND id <= ?", [after, through]) { $0.integer(0) }))
                    return 0
                }
            }
            for table in ["entry", "passage"] {
                _ = try await inPages(of: table) { after, through in
                    try deleteUnusedRows(of: table, after: after, through: through)
                    return 0
                }
            }
            guard isNoted else { return nil }
            try change { try deleteOrphanedRows(withText: false) }
        } catch {
            guard !isEnding else { return nil }
            logger.error("Could not delete the text and pictures of deleted recordings: \(String(describing: error))")
            return .recordsNotDeleted
        }
        do { try finishRemovingPictures() } catch {
            logger.error("Could not remove the vectors of deleted pictures: \(String(describing: error))")
            return .pictureDataNotRemoved
        }
        return nil
    }

    /// Uses of a microphone or output by an excluded app that could have touched this time,
    /// including the full uncertainty of a span's start and end.
    func excludedSoundUse(_ apps: ExcludedApps, from start: Date, to end: Date) throws -> [SpanRecord] {
        guard !apps.identifiers.isEmpty else { return [] }
        return try database.query(
            "SELECT \(Self.spanColumns(of: "use")) FROM \(Self.soundUses(ofApps: "?1", kinds: Self.soundUseKinds, from: "?2", to: "?3"))",
            [StateReading.encoded(apps.identifiers.sorted()), start, end], map: Self.spanRecord
        )
    }

    /// How many sounds recorded before each app had a track of its own hold time when one of
    /// the apps played sound or used a microphone: what `deleteRecordings(ofApps:)` cannot
    /// delete of their sound.
    /// - Parameter bundleIDs: The apps, in any letter case.
    func mixedSoundCount(ofApps bundleIDs: Set<String>) throws -> Int {
        try database.query(
            """
            SELECT COUNT(*) FROM sound WHERE track = '\(SoundTrack.mixed.kind)'
                AND \(Self.isSoundDuringUse(ofApps: "?1", kinds: Self.soundUseKinds))
            """,
            [identifiers(ofApps: bundleIDs).json]
        ) { Int($0.integer(0)) }.first ?? 0
    }

    /// The SQL that holds when a row of `sound` is a track of one of the apps in the JSON array `apps`.
    private static func isSoundOfApps(_ apps: String) -> String {
        "(track = '\(SoundTrack.application("").kind)' AND lower(bundleID) IN (SELECT value FROM json_each(\(apps))))"
    }

    /// The SQL that holds when a row of `sound` is the microphones' and holds time when one of
    /// the apps in the JSON array `apps` used a microphone, padded by the span's resolution,
    /// before the date `before` when one is given.
    private static func isMicrophone(heardByApps apps: String, before: String? = nil) -> String {
        """
        (track = '\(SoundTrack.microphone.kind)' AND \(isSoundDuringUse(ofApps: apps, kinds: [AudioStateSource.inputUseKind], before: before)))
        """
    }

    /// The kinds of state that say when an app used a microphone or played sound.
    private static let soundUseKinds = [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind]

    /// The name of the SQL function that says whether a use of sound is of one of the apps in a
    /// JSON array, by the rule that agents and playback go by (`RecordedApp`): of the app that
    /// the record names, or, when it names none, of the process that used the sound.
    static let soundUseOfAppsFunction = "isSoundUseOfApps"

    /// Defines `soundUseOfAppsFunction`. The answers of the latest records are kept, as many
    /// records of one app are alike.
    static func defineSoundUseOfApps(in database: SQLiteDatabase) throws {
        let answers = Mutex<(apps: String, excluded: ExcludedApps, known: [String: Bool])>(("", .none, [:]))
        try database.define(function: soundUseOfAppsFunction, argumentCount: 4) { call in
            guard let kind = call.text(0), let value = call.text(2), let apps = call.text(3) else { return call.answer(Int64(0)) }
            let identifier = call.text(1)
            let isOfApps = answers.withLock { answers -> Bool in
                if answers.apps != apps {
                    let identifiers = (try? JSONDecoder().decode([String].self, from: Data(apps.utf8))) ?? []
                    answers = (apps, ExcludedApps(Set(identifiers), counterparts: { _ in [] }), [:])
                }
                let key = "\(kind)\u{0}\(identifier ?? "")\u{0}\(value)"
                if let known = answers.known[key] { return known }
                let answer = RecordedApp.isExcluded(kind: kind, identifier: identifier, value: value, by: answers.excluded)
                if answers.known.count >= 10_000 { answers.known = [:] }
                answers.known[key] = answer
                return answer
            }
            call.answer(Int64(isOfApps ? 1 : 0))
        }
    }

    /// The SQL that holds when the span `span` is one of `kinds` of sound use by one of the apps
    /// in the JSON array `apps` (`soundUseOfAppsFunction`). The text of the record names one of
    /// them first, so the function reads only what may be theirs.
    private static func isSoundUse(ofApps apps: String, span: String, kinds: [String]) -> String {
        """
        \(span).kind IN (\(kinds.map { "'\($0)'" }.joined(separator: ", ")))
            AND EXISTS (SELECT 1 FROM json_each(\(apps)) AS app WHERE instr(lower(\(span).value), app.value) OR instr(lower(\(span).identifier), app.value))
            AND \(soundUseOfAppsFunction)(\(span).kind, \(span).identifier, \(span).value, \(apps))
        """
    }

    /// The SQL of the longest uncertainty of the states of `kinds`, read from their index,
    /// `span_resolution`: each statement holds the index's condition, so that SQLite may use it.
    private static func longestResolution(of kinds: [String]) -> String {
        "MAX(0, \(kinds.map { "COALESCE((SELECT MAX(resolution) FROM span WHERE \(isResolutionKind()) AND kind = '\($0)'), 0)" }.joined(separator: ", ")))"
    }

    /// The SQL of the rows `use` of the spans of `kinds` of sound use by one of the apps in the
    /// JSON array `apps` whose stretch, padded by its resolution, touches the time from `from`
    /// to `to` (SQL of dates). The R*Tree of spans by time finds them, padded by the longest
    /// resolution of those kinds; it rounds outward, so it finds every one.
    private static func soundUses(ofApps apps: String, kinds: [String], from: String, to: String) -> String {
        let pad = longestResolution(of: kinds)
        return """
        spanTime AS held CROSS JOIN span AS use ON use.id = held.id
        WHERE held.startDate < \(to) + \(pad) AND held.endDate > \(from) - \(pad)
            AND \(isSoundUse(ofApps: apps, span: "use", kinds: kinds))
            AND use.startDate - use.resolution < \(to) AND COALESCE(use.endDate, 1e300) + use.resolution > \(from)
        """
    }

    /// The SQL that holds when a row of `sound` holds any time of a span of `kinds` of sound use
    /// by one of the apps in the JSON array `apps`, padded by the span's resolution, before the
    /// date `before` when one is given. The R*Tree of sounds by time (`soundTime`) finds the
    /// sounds of each use's time, however long they are; it rounds outward, so it finds every
    /// one. The uses are read by their kind through `span_resolution`.
    static func isSoundDuringUse(ofApps apps: String, kinds: [String], before: String? = nil) -> String {
        let before = before.map { " AND heard.startDate < \($0) AND use.startDate - use.resolution < \($0)" } ?? ""
        return """
        sound.id IN (SELECT heard.id FROM span AS use
            CROSS JOIN soundTime AS held
                ON held.startDate < COALESCE(use.endDate, \(openSpanEnd)) + use.resolution AND held.endDate > use.startDate - use.resolution
            CROSS JOIN sound AS heard ON heard.id = held.id
            WHERE \(isSoundUse(ofApps: apps, span: "use", kinds: kinds)) AND \(isResolutionKind("use.kind"))
                AND heard.startDate < COALESCE(use.endDate, 1e300) + use.resolution
                AND COALESCE(heard.endDate, 1e300) > use.startDate - use.resolution\(before))
        """
    }

    /// The stretch of a sound before `moment`, to cut out of it, in samples from its start.
    private static func cuts(before moment: Date, of sound: SoundRecord) -> [Range<Int>] {
        cuts([0..<sample(moment, of: sound)], of: sound, keepingAfter: moment)
    }

    /// `cuts` ended `soundKeptBeforeMoment` before the moment, when the sound goes on after it:
    /// the packets kept from the moment on begin a little before it, and nothing after the
    /// moment is lost (`SoundFileCut.keeps`).
    private static func cuts(_ cuts: [Range<Int>], of sound: SoundRecord, keepingAfter moment: Date) -> [Range<Int>] {
        guard let end = sound.endDate, end > moment else { return cuts }
        let last = sample(moment, of: sound) - 2 * SoundFileCut.packetLength
        return cuts.compactMap { $0.lowerBound < last ? $0.lowerBound..<min($0.upperBound, last) : nil }
    }

    /// The sample of a sound at `moment`, from its start, rounded up.
    private static func sample(_ moment: Date, of sound: SoundRecord) -> Int {
        Int((moment.timeIntervalSince(sound.startDate) * Double(SoundTrack.sampleRate)).rounded(.up))
    }

    /// The sound changed between the reading of what to cut and the commit that would have cut it.
    private struct SoundChangedError: LocalizedError {
        var errorDescription: String? { "The sound changed while it was written again." }
    }

    /// The stretches of a sound of the microphones, in samples from its start, in which one of
    /// the apps used a microphone before `limit` and before the sound's end, padded by each
    /// use's resolution.
    private func microphoneCuts(of sound: SoundRecord, apps: String, until limit: Date) throws -> [Range<Int>] {
        let rate = Double(SoundTrack.sampleRate)
        let limit = min(limit, sound.endDate ?? limit)
        return try database.query(
            """
            SELECT MAX(use.startDate - use.resolution, ?2), MIN(COALESCE(use.endDate, 1e300) + use.resolution, ?3)
            FROM \(Self.soundUses(ofApps: "?1", kinds: [AudioStateSource.inputUseKind], from: "?2", to: "?3"))
            ORDER BY 1
            """,
            [apps, sound.startDate, limit]
        ) { row -> Range<Int> in
            let from = Int((row.date(0).timeIntervalSince(sound.startDate) * rate).rounded(.down))
            let to = Int((row.date(1).timeIntervalSince(sound.startDate) * rate).rounded(.up))
            return from..<max(from, to)
        }
    }

    /// Cuts out of a finished sound the stretches that `cuts` gives, in samples from its start,
    /// a try at a time: the sound or the stretches can change while it is written again
    /// (`SoundChangedError`), and then it is read again. A sound still being recorded is left
    /// as it is.
    private func cut(_ sound: SoundRecord, into result: inout RecordingsDeletion, cuts: (SoundRecord) throws -> [Range<Int>]) async {
        var current = sound
        for attempt in 1...Self.chunkRewriteAttempts {
            guard !isEnding else { return }
            guard current.endDate != nil else {
                result.note(.soundBeingRecorded)
                return
            }
            do {
                if try await cutOnce(current, cuts: cuts) { result.deleted.sounds += 1 }
                removeJustListed()
                await finished(.sound)
                return
            } catch is SoundChangedError where attempt < Self.chunkRewriteAttempts {
                do {
                    guard let again = try database.query(
                        "SELECT \(Self.soundColumns) FROM \(Self.soundJoin) WHERE sound.id = ?", [current.id], map: Self.soundRecord
                    ).compactMap({ $0 }).first else { return }
                    current = again
                } catch {
                    logger.error("Could not read sound \(current.id) again: \(String(describing: error))")
                    result.note(.recordsNotDeleted)
                    return
                }
            } catch {
                logger.error("Could not cut sound \(current.id): \(String(describing: error))")
                result.note(.recordsNotDeleted)
                return
            }
        }
    }

    /// Writes the parts of a finished sound that lie outside the stretches that `cuts` gives to
    /// new files, and puts them in its place, of the same track. `cuts` is read again in the
    /// change that puts the parts in place, and the sound is cut again when it or they changed
    /// meanwhile (`SoundChangedError`). Of a sound whose file is gone or holds no sound, what
    /// was said in those parts is kept.
    /// - Returns: Whether anything was cut.
    private func cutOnce(_ sound: SoundRecord, cuts: (SoundRecord) throws -> [Range<Int>]) async throws -> Bool {
        guard let endDate = sound.endDate else { return false }
        let rate = Double(SoundTrack.sampleRate)
        let length = Int((endDate.timeIntervalSince(sound.startDate) * rate).rounded())
        let stretches = try cuts(sound)
        guard !stretches.isEmpty else { return false }
        // What is kept: the stretches between the cuts, the first from the sound's start and the last to its end.
        var kept: [Range<Int>] = []
        var from = 0
        for stretch in stretches {
            if stretch.lowerBound > from { kept.append(from..<max(from, min(stretch.lowerBound, length))) }
            from = max(from, stretch.upperBound)
        }
        if from < length { kept.append(from..<Int.max) }
        kept.removeAll { $0.isEmpty }
        /// Whether the sound and its stretches are still as they were read.
        func isUnchanged(_ current: [SoundRecord]) throws -> Bool {
            guard !isClosed else { throw LibraryClosedError() }
            return try current.contains(sound) && cuts(sound) == stretches
        }
        // The other tracks in the same file: what was recorded of every app together, before
        // each app had a track of its own.
        let others = try database.query(
            "SELECT \(Self.soundColumns) FROM \(Self.soundJoin) WHERE soundFile.relativePath = ? AND sound.id != ?", [sound.relativePath, sound.id],
            map: Self.soundRecord
        ).compactMap { $0 }
        // The new files, each listed to remove before it is made, so that a file no row comes
        // to name goes even when the app stops while it is written.
        func newFile() -> (relativePath: String, path: String) {
            let relativePath = location.soundRelativePath(id: sound.id, startDate: sound.startDate)
            return (relativePath, location.pathInLibrary(ofSound: relativePath))
        }
        let parts = kept.map { _ in newFile() }
        let rewrites = others.map { ($0, newFile()) }
        let paths = parts.map(\.path) + rewrites.map(\.1.path)
        try change {
            for path in paths { try noteRemoval(ofFileAt: path) }
        }
        filesBeingWritten.formUnion(paths)
        defer { filesBeingWritten.subtract(paths) }
        let source = location.soundURL(relativePath: sound.relativePath)
        // The actor is free while the files are written: recording and transcription go on.
        let written: [SoundFileCut.Part?]
        do {
            written = try await SoundFileCut.write(
                trackIndex: sound.trackIndex, of: source, ranges: kept, to: parts.map { location.soundURL(relativePath: $0.relativePath) }
            )
        } catch SoundFileCut.Failure.noSound {
            await finished(.soundWritten)
            try keepSpeech(of: sound, in: zip(parts.map(\.relativePath), kept).map { ($0, $1.clamped(to: 0..<length)) }, isUnchanged: isUnchanged)
            return true
        }
        var copies: [Int64: SoundFileCut.Part] = [:]
        for (other, file) in rewrites {
            copies[other.id] = try await SoundFileCut.write(
                trackIndex: other.trackIndex, of: source, ranges: [0..<Int.max], to: [location.soundURL(relativePath: file.relativePath)]
            ).first ?? nil
        }
        await finished(.soundWritten)
        try change {
            let current = try database.query(
                "SELECT \(Self.soundColumns) FROM \(Self.soundJoin) WHERE soundFile.relativePath = ? ORDER BY sound.id",
                [sound.relativePath], map: Self.soundRecord
            ).compactMap { $0 }
            guard try isUnchanged(current), current == (others + [sound]).sorted(by: { $0.id < $1.id }) else { throw SoundChangedError() }
            // Make file records only for completed copies, atomically with their references.
            func store(_ file: (relativePath: String, path: String), size: Int64) throws -> Int64 {
                try database.run("DELETE FROM fileToRemove WHERE path = ?", file.path)
                try database.run("INSERT INTO soundFile (relativePath, byteCount) VALUES (?, ?)", file.relativePath, size)
                return database.lastInsertedRowID
            }
            for (file, part) in zip(parts, written) {
                guard let part, part.sampleCount > 0 else { continue }
                let fileID = try store(file, size: part.byteCount)
                try database.run(
                    "INSERT INTO sound (fileID, trackIndex, track, bundleID, startDate, endDate) SELECT ?, 0, track, bundleID, ?, ? FROM sound WHERE id = ?",
                    fileID, sound.startDate.addingTimeInterval(Double(part.start) / rate),
                    sound.startDate.addingTimeInterval(Double(part.start + part.sampleCount) / rate), sound.id
                )
            }
            for (other, file) in rewrites {
                guard let copy = copies[other.id] else { throw SoundChangedError() }
                let fileID = try store(file, size: copy.byteCount)
                try database.run("UPDATE sound SET fileID = ?, trackIndex = 0 WHERE id = ?", fileID, other.id)
            }
            try deleteSounds(ids: [sound.id])
        }
        return true
    }

    /// Puts in place of a sound without a file that can be read a sound for each of `parts` in
    /// which something was said, with that speech, and deletes the rest. The path of each part's
    /// file is of none: there is nothing to write to it.
    private func keepSpeech(
        of sound: SoundRecord, in parts: [(relativePath: String, range: Range<Int>)], isUnchanged: ([SoundRecord]) throws -> Bool
    ) throws {
        let rate = Double(SoundTrack.sampleRate)
        try change {
            let current = try database.query("SELECT \(Self.soundColumns) FROM \(Self.soundJoin) WHERE sound.id = ?", [sound.id], map: Self.soundRecord)
            guard try isUnchanged(current.compactMap { $0 }) else { throw SoundChangedError() }
            for (relativePath, range) in parts {
                let start = sound.startDate.addingTimeInterval(Double(range.lowerBound) / rate)
                let end = sound.startDate.addingTimeInterval(Double(range.upperBound) / rate)
                let said = try database.query(
                    "SELECT id FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') = ? AND startDate >= ? AND endDate <= ?",
                    [sound.id, start, end]
                ) { $0.integer(0) }
                guard !said.isEmpty else { continue }
                try database.run("INSERT INTO soundFile (relativePath, byteCount) VALUES (?, 0)", relativePath)
                let fileID = database.lastInsertedRowID
                try database.run(
                    "INSERT INTO sound (fileID, trackIndex, track, bundleID, startDate, endDate, textState) SELECT ?, 0, track, bundleID, ?, ?, ? FROM sound WHERE id = ?",
                    fileID, start, end, TextState.unreadable.rawValue, sound.id
                )
                try database.run(
                    "UPDATE span SET value = json_set(value, '$.sound', ?) WHERE id IN (SELECT value FROM json_each(?))", database.lastInsertedRowID, Self.jsonArray(said)
                )
            }
            try deleteSounds(ids: [sound.id])
        }
    }

    /// The SQL that holds when the span `span` is a window of one of the apps in the JSON array
    /// `apps`, in lower case.
    private static func isWindow(ofApps apps: String, span: String) -> String {
        "\(span).kind = '\(SpanRecord.windowKind)' AND lower(json_extract(\(span).value, '$.bundleID')) IN (SELECT value FROM json_each(\(apps)))"
    }

    /// The SQL that holds when the window span `window` is on the display `display`, with its
    /// middle or with any other part of it.
    private static func isOnDisplay(_ display: String, window: String) -> String {
        """
        (json_extract(\(window).value, '$.displayID') = \(display)
            OR EXISTS (SELECT 1 FROM json_each(\(window).value, '$.otherDisplayIDs') AS other WHERE other.value = \(display)))
        """
    }

    /// The SQL that selects the frames (`id`, `chunkID`) that show one of the apps in the JSON
    /// array `apps`: those taken on a display while a window of one of them was on it, in front
    /// or behind, and those of a window of theirs. The windows on screen are read every few
    /// seconds, so a window's stretch reaches as far before its start and after its end as
    /// either is uncertain (`resolution`). A window fully covered by another counts too: the
    /// library does not know which pixels of a frame are whose. Only frames taken before the date
    /// `before` are selected.
    ///
    /// Here and in the conditions below, `CROSS JOIN` keeps the order written: the apps' windows
    /// or uses are read once, and an index finds what was recorded in their time. Left to choose,
    /// SQLite can compare every recording with every window, which takes minutes in a large library.
    static func frames(showingApps apps: String, before: String) -> String {
        let windows = "\(isWindow(ofApps: apps, span: "window")) AND window.startDate - window.resolution < \(before)"
        return """
            SELECT frame.id, frame.chunkID FROM span AS window CROSS JOIN frame CROSS JOIN chunk ON chunk.id = frame.chunkID
            WHERE \(windows) AND \(shows("window", before: before, byTime: false))
            UNION
            SELECT frame.id, frame.chunkID FROM span AS window CROSS JOIN frame CROSS JOIN chunk ON chunk.id = frame.chunkID
            WHERE \(windows) AND \(shows("window", before: before, byTime: true))
            """
    }

    /// The SQL that holds when a row of `frame`, of the row of `chunk`, was taken before the date
    /// `before` and shows the window span `window`: as a frame of that window (`byTime` false),
    /// or as one taken on a display while the window was on it (`byTime`). One upper bound of the
    /// frame's date, the earlier of the two, lets SQLite read the frames of a window's time by
    /// their dates alone.
    private static func shows(_ window: String, before: String, byTime: Bool) -> String {
        let taken = byTime
            ? """
            frame.date >= \(window).startDate - \(window).resolution
                AND frame.date < MIN(COALESCE(\(window).endDate + \(window).resolution, 1e300), \(before))
            """
            : "frame.windowSpanID = \(window).id AND frame.date < \(before)"
        return "\(taken) AND \(isOnDisplay("chunk.displayID", window: window))"
    }

    /// The SQL that holds when the span `span` tells which app a recording that is left is of:
    /// a window, for the frames taken on its display while it was on screen, the markers of its
    /// stretch and, when in front, the typing, clicks and selections that name no app; a use of
    /// a microphone or an output, for the sound of the microphones or of every app together in
    /// its stretch. Each is padded by the span's resolution, as when the recordings of apps are
    /// deleted and when playback silences an excluded app. With `before`, only recordings from
    /// before that date count.
    private static func isEvidence(_ span: String, before: String = "1e300") -> String {
        let start = "\(span).startDate - \(span).resolution"
        let end = "COALESCE(\(span).endDate, 1e300) + \(span).resolution"
        let input = [InputEventRecorder.clickKind, InputEventRecorder.dragKind, InputEventRecorder.keyPressKind, InputEventRecorder.typedTextKind, InputEventRecorder.clipboardKind]
        // The events are read by their date: by the index of their apps SQLite would read every
        // event that names none, for each window.
        let heard = "sound.track IN ('\(SoundTrack.microphone.kind)', '\(SoundTrack.mixed.kind)') AND sound.startDate < MIN(\(end), \(before)) AND COALESCE(sound.endDate, 1e300) > \(start)"
        return """
        ((\(span).kind = '\(SpanRecord.windowKind)' AND (
            EXISTS (SELECT 1 FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID WHERE \(shows(span, before: before, byTime: true)))
            OR EXISTS (SELECT 1 FROM marker WHERE marker.date >= \(start) AND marker.date < MIN(\(end), \(before)))
            OR (json_extract(\(span).value, '$.isFront') AND (
                EXISTS (SELECT 1 FROM span AS chosen
                    WHERE chosen.kind = '\(SelectionStateSource.kind)' AND json_extract(chosen.value, '$.bundleID') IS NULL
                        AND chosen.startDate >= \(span).startDate AND chosen.startDate < MIN(COALESCE(\(span).endDate, 1e300), \(before)))
                OR EXISTS (SELECT 1 FROM event INDEXED BY event_date
                    WHERE event.date >= \(span).startDate AND event.date < MIN(COALESCE(\(span).endDate, 1e300), \(before))
                        AND event.kind IN (\(input.map { "'\($0)'" }.joined(separator: ", ")))
                        AND json_extract(event.value, '$.bundleID') IS NULL AND json_extract(event.value, '$.target.bundleID') IS NULL)))))
        OR (\(span).kind IN ('\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)') AND EXISTS (
            SELECT 1 FROM soundTime AS held CROSS JOIN sound ON sound.id = held.id
            WHERE held.startDate < MIN(\(end), \(before)) AND held.endDate > \(start) AND \(heard))))
        """
    }

    /// The SQL that holds when a row of `marker` falls in a stretch when a window of one of the
    /// apps in the JSON array `apps` was on screen, in front or behind, as far as its start and
    /// end are uncertain.
    static func isMarker(ofApps apps: String) -> String {
        """
        marker.date IN (SELECT marker.date FROM span AS shown
            CROSS JOIN marker ON marker.date >= shown.startDate - shown.resolution AND marker.date < COALESCE(shown.endDate + shown.resolution, 1e300)
            WHERE \(isWindow(ofApps: apps, span: "shown")))
        """
    }

    /// The SQL that holds when the date `date` falls in a stretch when a window of one of the
    /// apps in the JSON array `apps` was in front: from its start up to, not including, its end.
    private static func isInFront(ofApps apps: String, at date: String) -> String {
        """
        EXISTS (SELECT 1 FROM spanTime AS held CROSS JOIN span AS front ON front.id = held.id
            WHERE held.startDate <= \(date) AND held.endDate >= \(date)
            AND \(isWindow(ofApps: apps, span: "front")) AND json_extract(front.value, '$.isFront')
            AND front.startDate <= \(date) AND \(date) < COALESCE(front.endDate, 1e300))
        """
    }

    /// The SQL that holds when a row of `span` is a record of one of the apps in the JSON array
    /// `apps`, in lower case: by its app; for what played, by the app it played for; for a
    /// selection that names no app, by when one of them was in front. The stretches in which
    /// an app used sound are not among them: playback silences the app by them.
    static func isSpan(ofApps apps: String) -> String {
        """
        kind NOT IN ('speech', '\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)') AND (
            lower(CASE WHEN kind = '\(SpanRecord.nowPlayingKind)' THEN COALESCE(json_extract(value, '$.parentBundleID'), json_extract(value, '$.bundleID'))
                ELSE json_extract(value, '$.bundleID') END) IN (SELECT value FROM json_each(\(apps)))
            OR (kind = '\(SelectionStateSource.kind)' AND json_extract(value, '$.bundleID') IS NULL AND \(isInFront(ofApps: apps, at: "span.startDate"))))
        """
    }

    /// The SQL that holds when a row of `event` is a record of one of the apps in the JSON array
    /// `apps`, in lower case: by its app; a launch or a quit by its identifier; a click stored
    /// before clicks named their app by the element clicked; input that names no app by when
    /// one of them was in front.
    static func isEvent(ofApps apps: String) -> String {
        let input = [InputEventRecorder.clickKind, InputEventRecorder.dragKind, InputEventRecorder.keyPressKind, InputEventRecorder.typedTextKind, InputEventRecorder.clipboardKind]
        return """
        (lower(COALESCE(json_extract(value, '$.bundleID'), json_extract(value, '$.target.bundleID'))) IN (SELECT value FROM json_each(\(apps)))
            OR (kind IN ('\(ActivityController.applicationLaunchedKind)', '\(ActivityController.applicationQuitKind)') AND lower(identifier) IN (SELECT value FROM json_each(\(apps))))
            OR (kind IN (\(input.map { "'\($0)'" }.joined(separator: ", "))) AND json_extract(value, '$.bundleID') IS NULL
                AND json_extract(value, '$.target.bundleID') IS NULL AND \(isInFront(ofApps: apps, at: "event.date"))))
        """
    }

    /// A frame's row and the place of its picture in the chunk's movie.
    private struct FrameInChunk: Equatable {
        let id: Int64
        let index: Int
    }

    /// How the frames of one chunk stand to apps whose recordings are deleted.
    private struct ChunkOfApps: Equatable {
        let id: Int64
        let relativePath: String
        let isSealed: Bool
        let width: Int
        let height: Int
        /// Every frame of the chunk, in the order it holds them.
        let frames: [FrameInChunk]
        /// The frames from before the moment that show one of the apps (`frames(showingApps:before:)`), or all of them.
        let deleted: Set<Int64>
    }

    /// The chunk changed between the reading of its frames and the commit that would have
    /// changed them.
    private struct ChunkChangedError: LocalizedError {
        var errorDescription: String? { "The chunk changed while it was written again." }
    }

    /// How many times a chunk or a sound that keeps changing while it is written again is tried.
    private static let chunkRewriteAttempts = 3

    /// The chunk with the apps' frames in it, or with all of them with `nil`; `nil` when it is gone.
    /// The SQL of the frames of the movie `?1` in their order, each with its number, its place
    /// in the movie and whether it goes: taken before the date `?3` and, `ofApps`, showing one
    /// of the apps in the JSON array `?2`, else taken from the date `?2` on. Each frame is looked up alone: its window by its
    /// number, and the windows of its time by the R*Tree of spans, padded by the longest
    /// resolution of a window.
    static func framesInChunk(ofApps: Bool) -> String {
        let pad = longestResolution(of: [SpanRecord.windowKind])
        let isOfApps = !ofApps ? "frame.date >= ?2 AND frame.date < ?3" : """
            frame.date < ?3 AND (
                EXISTS (SELECT 1 FROM span AS window WHERE window.id = frame.windowSpanID
                    AND \(isWindow(ofApps: "?2", span: "window")) AND \(isOnDisplay("chunk.displayID", window: "window")))
                OR EXISTS (SELECT 1 FROM spanTime AS held CROSS JOIN span AS window ON window.id = held.id
                    WHERE held.startDate <= frame.date + \(pad) AND held.endDate >= frame.date - \(pad)
                        AND \(isWindow(ofApps: "?2", span: "window")) AND \(shows("window", before: "?3", byTime: true))))
            """
        return """
            SELECT frame.id, frame.chunkIndex, \(isOfApps)
            FROM frame CROSS JOIN chunk ON chunk.id = frame.chunkID WHERE frame.chunkID = ?1 ORDER BY frame.chunkIndex
            """
    }

    private func chunkOfApps(_ id: Int64, apps: String?, since start: Date, before moment: Date) throws -> ChunkOfApps? {
        guard let (relativePath, isSealed, width, height) = try database.query(
            "SELECT relativePath, isSealed, width, height FROM chunk WHERE id = ?", [id],
            map: { ($0.text(0), $0.integer(1) != 0, Int($0.integer(2)), Int($0.integer(3))) }
        ).first else { return nil }
        var frames: [FrameInChunk] = []
        var deleted = Set<Int64>()
        for (frame, index, isOfApps) in try database.query(
            Self.framesInChunk(ofApps: apps != nil),
            [id, (apps as (any SQLiteBindable)?) ?? start, moment],
            map: { ($0.integer(0), Int($0.integer(1)), $0.integer(2) != 0) }
        ) {
            frames.append(FrameInChunk(id: frame, index: index))
            if isOfApps { deleted.insert(frame) }
        }
        return ChunkOfApps(id: id, relativePath: relativePath, isSealed: isSealed, width: width, height: height, frames: frames, deleted: deleted)
    }

    /// Deletes the frames of apps from before `moment` in one chunk, or all frames from `start`
    /// up to it with `nil`, with their pixels, a try at a time. The old file goes as soon as the commit
    /// that stopped naming it is on the disk, so that the disk never holds every chunk twice.
    private func deleteFrames(
        ofApps apps: String?, since start: Date = .distantPast, before moment: Date, inChunk id: Int64, into result: inout RecordingsDeletion
    ) async {
        for attempt in 1...Self.chunkRewriteAttempts {
            do {
                guard let chunk = try chunkOfApps(id, apps: apps, since: start, before: moment), !chunk.deleted.isEmpty else { return }
                guard chunk.isSealed || waitingChunks.withLock({ $0.setAside.contains(id) }) else {
                    result.note(.chunksBeingWritten)
                    return
                }
                try await deleteFrames(of: chunk, apps: apps, since: start, before: moment)
                removeJustListed()
                result.deleted.frames += chunk.deleted.count
                if chunk.deleted.count == chunk.frames.count { result.deleted.chunks += 1 }
                await finished(.chunk)
                return
            } catch is ChunkChangedError where attempt < Self.chunkRewriteAttempts {
                continue
            } catch {
                guard !isEnding else { return }
                logger.error("Could not write chunk \(id) again without the deleted frames: \(String(describing: error))")
                result.note(.recordsNotDeleted)
                return
            }
        }
    }

    private func deleteFrames(of chunk: ChunkOfApps, apps: String?, since start: Date, before moment: Date) async throws {
        let kept = chunk.frames.filter { !chunk.deleted.contains($0.id) }
        let path = location.pathInLibrary(ofChunk: chunk.relativePath)
        guard !kept.isEmpty else {
            try change {
                recordingChanged()
                guard try chunkOfApps(chunk.id, apps: apps, since: start, before: moment) == chunk else { throw ChunkChangedError() }
                permittedRows.recordsWereDeleted()
                try database.run("DELETE FROM frame WHERE chunkID = ?", chunk.id)
                try database.run("DELETE FROM chunk WHERE id = ?", chunk.id)
                try noteRemoval(ofFileAt: path)
                try noteOrphanedRows()
            }
            return
        }
        _ = try await rewriteMovie(ofChunk: chunk.id, at: chunk.relativePath, width: chunk.width, height: chunk.height, keeping: kept) {
            recordingChanged()
            guard try chunkOfApps(chunk.id, apps: apps, since: start, before: moment) == chunk else { throw ChunkChangedError() }
            permittedRows.recordsWereDeleted()
            try database.run("DELETE FROM frame WHERE id IN (SELECT value FROM json_each(?))", Self.jsonArray(Array(chunk.deleted)))
            try noteOrphanedRows()
        }
    }

    /// Writes the movie of a chunk again with the frames `kept` alone, in a new file, and has
    /// the chunk's rows name it.
    /// - Parameter deletion: Deletes the rows of the other frames, in the change that names the
    ///   new file. It throws when the chunk is no longer as it was.
    private func rewriteMovie(
        ofChunk id: Int64, at relativePath: String, width: Int, height: Int, keeping kept: [FrameInChunk], deletion: () throws -> Void
    ) async throws -> (relativePath: String, byteCount: Int64) {
        let rewritten = location.chunkRelativePath(rewriting: relativePath, id: id)
        let rewrittenPath = location.pathInLibrary(ofChunk: rewritten)
        // The new file is listed to remove before it is made, so that a file no row comes to
        // name goes even when the app stops while it is written. A sweep meanwhile spares it.
        try change { try noteRemoval(ofFileAt: rewrittenPath) }
        filesBeingWritten.insert(rewrittenPath)
        defer { filesBeingWritten.remove(rewrittenPath) }
        // The actor is free while the file is written: capture and the indexers go on.
        let byteCount = try await ChunkRewrite.write(
            kept.map(\.index), ofChunkAt: location.chunkURL(relativePath: relativePath),
            to: location.chunkURL(relativePath: rewritten), width: width, height: height
        )
        try change {
            // A library closed meanwhile may have given its folder to another, which removed
            // the new file as one that no row names.
            guard !isClosed else { throw LibraryClosedError() }
            try deletion()
            for (index, frame) in kept.enumerated() where frame.index != index {
                try database.run("UPDATE frame SET chunkIndex = ? WHERE id = ?", index, frame.id)
            }
            try database.run(
                "UPDATE chunk SET relativePath = ?, frameCount = ?, byteCount = ? WHERE id = ?", rewritten, kept.count, byteCount, id
            )
            try database.run("DELETE FROM fileToRemove WHERE path = ?", rewrittenPath)
            try noteRemoval(ofFileAt: location.pathInLibrary(ofChunk: relativePath))
        }
        return (rewritten, byteCount)
    }

    /// Notes, in a change that deletes frames, that text and pictures may be left that nothing
    /// shows any more, until they and their vectors are gone (`finishRemovingPictures()`):
    /// when the app stops before, or that fails, the next launch does it
    /// (`deleteOrphanedRowsIfNoted()`).
    private func noteOrphanedRows() throws {
        try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('\(Self.orphanedRowsProperty)', '1')")
    }

    private static let orphanedRowsProperty = "orphanedRowsLeft"

    // The entry index lives on another actor. Acknowledging one comparison
    // must not clear the note of another deletion committed while it ran.
    private func noteEntryRemoval() throws {
        try database.run("INSERT OR REPLACE INTO property (name, value) VALUES ('entryVectorsLeft', ?)", UUID().uuidString)
    }

    func pendingEntryRemoval() throws -> String? {
        try commit()
        return try database.query("SELECT value FROM property WHERE name = 'entryVectorsLeft'") { $0.text(0) }.first
    }

    func finishedEntryRemoval(_ token: String) throws {
        try change {
            try database.run("DELETE FROM property WHERE name = 'entryVectorsLeft' AND value = ?", token)
        }
    }

    /// Leave the note until the files themselves agree with the committed rows.
    private func finishRemovingPictures() throws {
        if pictureVectors != nil {
            try reconcilePictureVectors()
        } else {
            let kept = Set(try database.query("SELECT id FROM picture") { $0.integer(0) })
            try VectorStore.removeUnreferenced(in: location.pictureVectorsDirectory, keeping: kept)
        }
        try change { try database.run("DELETE FROM property WHERE name = ?", Self.orphanedRowsProperty) }
    }

    /// A frame can detach its former reading and, through it, its document,
    /// entries and passages. Collect their keys before cascading deletes remove
    /// the links. An indexed lookup for each key keeps work local to this commit.
    private func candidates(for replacements: Set<Int64>) throws -> (readings: String, entries: [Int64], passages: String) {
        let former = Self.jsonArray(Array(replacements))
        let descriptions = try database.query(
            "SELECT descriptionID FROM reading WHERE id IN (SELECT value FROM json_each(?)) AND descriptionID IS NOT NULL",
            [former], map: { $0.integer(0) }
        )
        let readings = Self.jsonArray(Array(replacements.union(descriptions)))
        let uses = try database.query(
            "SELECT passageID, entryID FROM readingPassage WHERE readingID IN (SELECT value FROM json_each(?))",
            [readings], map: { (passage: $0.integer(0), entry: $0.optionalInteger(1)) }
        )
        let titles = try database.query(
            "SELECT id FROM entry WHERE passageID IS NULL AND descriptionID IN (SELECT value FROM json_each(?))",
            [readings], map: { $0.integer(0) }
        )
        return (readings, titles + uses.compactMap(\.entry), Self.jsonArray(uses.map(\.passage)))
    }

    // json_extract has no column affinity. Unary + on the other operand
    // lets SQLite seek the integer key in the span_reading expression index.
    private static func noSpan(_ key: String) -> String {
        "NOT EXISTS (SELECT 1 FROM span WHERE json_extract(value, '$.reading') = +\(key))"
    }

    // Window descriptions are reached through the detached children of each
    // document and checked again after the last child goes.
    private static let detachedReading = """
        source != '\(TextReading.Source.window.rawValue)'
        AND NOT EXISTS (SELECT 1 FROM frame WHERE frame.readingID = reading.id)
        AND \(noSpan("reading.id"))
        """

    /// A reading goes when no frame and no span names it. A description stays
    /// while a reading stands in its document. An entry goes with the last use
    /// of its passage in that document, a passage with its last use anywhere.
    /// Removing recordings checks the entire library. Replacing text checks only
    /// the dependencies of the affected frames.
    private func deleteOrphanedText(replacing replacements: Set<Int64>? = nil) throws {
        let keys = try replacements.map { try candidates(for: $0) }
        // Keep the two statement shapes separate. An OR with a null parameter
        // would cause SQLite to scan the table even for a single replacement.
        let scope = keys == nil ? "?1 IS NULL" : "id IN (SELECT value FROM json_each(?1))"
        let readings = try database.query(
            "DELETE FROM reading WHERE \(scope) AND \(Self.detachedReading) RETURNING id",
            [keys?.readings], map: { $0.integer(0) }
        )
        try blocks.removeValues(of: .readingLayout, rows: readings)
        // Remove entries before their descriptions so that the count includes
        // entries that would otherwise disappear through the foreign key.
        try database.run(
            """
            DELETE FROM entry WHERE \(scope) AND (
                (passageID IS NULL AND \(Self.noSpan("entry.descriptionID"))) OR
                (passageID IS NOT NULL AND NOT EXISTS (SELECT 1 FROM main.entryUse WHERE entryID = entry.id)
                    AND NOT EXISTS (SELECT 1 FROM temp.recentEntryUse WHERE entryID = entry.id))
            )
            """, keys.map { Self.jsonArray($0.entries) }
        )
        let entriesRemoved = database.changedRowCount > 0
        try database.run(
            """
            DELETE FROM reading WHERE \(scope) AND source = ?2 AND \(Self.noSpan("reading.id"))
                AND NOT EXISTS (SELECT 1 FROM frame WHERE frame.readingID = reading.id)
                AND NOT EXISTS (SELECT 1 FROM reading AS child WHERE child.descriptionID = reading.id)
            """, keys?.readings, TextReading.Source.window.rawValue
        )
        let descriptionsRemoved = database.changedRowCount > 0
        let passages = try database.query(
            """
            DELETE FROM passage WHERE \(scope)
                AND NOT EXISTS (SELECT 1 FROM entry WHERE entry.passageID = passage.id)
                AND NOT EXISTS (SELECT 1 FROM readingPassage WHERE entryID IS NULL AND passageID = passage.id)
            RETURNING id
            """,
            [keys?.passages], map: { $0.integer(0) }
        )
        try blocks.removeValues(of: .passageText, rows: passages)
        // SQLite does not count entries deleted by a description’s cascade.
        if entriesRemoved || descriptionsRemoved {
            try noteEntryRemoval()
            entryRemovalCount += 1
            if let keys, !descriptionsRemoved, let count = progressChanges?.entries.count,
               count + keys.entries.count <= SemanticIndex.identifierPageSize {
                progressChanges?.entries.formUnion(keys.entries)
            } else {
                progressChanges = nil
            }
        }
        if !readings.isEmpty || descriptionsRemoved {
            try hashes.readings.rowsWereDeleted()
            try entryUses.readingsWereDeleted()
            // The words of deleted readings are not kept in memory either.
            readingWords = ReadingWords()
        }
        if !passages.isEmpty { try hashes.passages.rowsWereDeleted() }
    }

    /// Deletes the entries or passages (`table`) numbered after `after` up to `through` that
    /// nothing uses, as `deleteOrphanedText` does.
    private func deleteUnusedRows(of table: String, after: Int64, through: Int64) throws {
        if table == "entry" {
            try database.run(
                """
                DELETE FROM entry WHERE id > ?1 AND id <= ?2 AND (
                    (passageID IS NULL AND \(Self.noSpan("entry.descriptionID"))) OR
                    (passageID IS NOT NULL AND NOT EXISTS (SELECT 1 FROM main.entryUse WHERE entryID = entry.id)
                        AND NOT EXISTS (SELECT 1 FROM temp.recentEntryUse WHERE entryID = entry.id))
                )
                """, after, through
            )
            guard database.changedRowCount > 0 else { return }
            try noteEntryRemoval()
            entryRemovalCount += 1
            progressChanges = nil
            return
        }
        let passages = try database.query(
            """
            DELETE FROM passage WHERE id > ?1 AND id <= ?2
                AND NOT EXISTS (SELECT 1 FROM entry WHERE entry.passageID = passage.id)
                AND NOT EXISTS (SELECT 1 FROM readingPassage WHERE entryID IS NULL AND passageID = passage.id)
            RETURNING id
            """,
            [after, through], map: { $0.integer(0) }
        )
        guard !passages.isEmpty else { return }
        try blocks.removeValues(of: .passageText, rows: passages)
        try hashes.passages.rowsWereDeleted()
    }

    /// Removing recordings can also leave pictures, artwork and the looks of
    /// apps without a record to show them for.
    /// - Parameter withText: Whether the text is looked at too; without, it was already.
    private func deleteOrphanedRows(withText: Bool = true) throws {
        if withText { try deleteOrphanedText() }
        try database.execute("DELETE FROM picture WHERE id NOT IN (SELECT pictureID FROM framePicture)")
        try hashes.pictures.rowsWereDeleted()
        try database.execute(
            """
            DELETE FROM artwork WHERE name NOT IN (
                SELECT json_extract(value, '$.artwork') FROM span INDEXED BY span_nowPlaying
                WHERE kind = '\(SpanRecord.nowPlayingKind)' AND json_extract(value, '$.artwork') IS NOT NULL
            )
            """
        )
        let recorded = """
            SELECT lower(bundleID) FROM (\(Self.recordedApplications(in: "span")))
            UNION ALL
            SELECT lower(bundleID) FROM (\(Self.recordedApplications(in: "event")))
            """
        try database.run("DELETE FROM application WHERE bundleID IS NULL OR lower(bundleID) NOT IN (\(recorded))")
        try database.run("DELETE FROM storeApplication WHERE lower(bundleID) NOT IN (\(recorded))")
    }
}
