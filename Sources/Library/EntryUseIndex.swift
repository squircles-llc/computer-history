import Foundation

/// How the readings that show an entry are found: the uses of the entry's passage
/// (`readingPassage`), by entry.
///
/// A reading is new, but the passages it shows are often old, so its uses name entries
/// anywhere among the others, and an ordinary index of uses by entry changes a page of its
/// own for nearly every use: it was the largest writer of the library. The index is
/// therefore in two parts, as in a log-structured merge tree (O'Neil and others, 1996), as
/// `HashIndex` is for hashes: the uses of the newest readings are in a table in memory
/// (`temp.recentEntryUse`), and the others in a table by entry (`entryUse`). When the part
/// in memory holds a tenth as many as the table, a size ratio of 10 as in LevelDB and
/// RocksDB, its uses are moved into the table in its order, in one transaction, so that each
/// page of the table is written once for all the uses that fall on it. The part in memory
/// needs no file: it is the uses of the readings after the last one moved (`property`),
/// read again when the library is opened.
///
/// Both parts are tables of one shape, in the order a search reads them: by entry, the
/// uses in front of the window before those behind it, the latest reading first. Temporary
/// triggers keep the part in memory, or the table for a reading moved already, in step with
/// `readingPassage` within each transaction, so that a change undone is undone in both. A
/// use is in exactly one part.
nonisolated final class EntryUseIndex {
    private unowned let database: SQLiteDatabase
    /// How many uses the table by entry holds; `nil` until counted.
    private var movedCount: Int?

    /// The property that holds the last reading whose uses are in the table by entry.
    private static let property = "entryUseReading"
    /// How many times as many uses the table by entry holds as the part in memory may.
    private static let sizeRatio = 10
    /// The last reading whose uses are in the table by entry, in SQL.
    private static let moved = "(SELECT CAST(value AS INTEGER) FROM main.property WHERE name = '\(property)')"
    /// The columns of a use, from a row of `readingPassage`.
    private static func use(_ row: String) -> String {
        "\(row).entryID, \(row).part = \(TextReading.Part.elsewhere.rawValue), \(row).readingID, \(row).position"
    }

    /// Makes the part in memory and the triggers that keep both parts; the library's
    /// connection must outlive this object.
    init(database: SQLiteDatabase) throws {
        self.database = database
        try database.execute(
            """
            CREATE TEMP TABLE recentEntryUse (
                entryID INTEGER NOT NULL,
                isBehind INTEGER NOT NULL,
                readingID INTEGER NOT NULL,
                position INTEGER NOT NULL,
                PRIMARY KEY (entryID, isBehind, readingID DESC, position)
            ) WITHOUT ROWID;
            INSERT INTO temp.recentEntryUse SELECT \(Self.use("use")) FROM main.readingPassage AS use
            WHERE use.readingID > \(Self.moved) AND use.entryID IS NOT NULL;
            CREATE TEMP TRIGGER entryUse_insert AFTER INSERT ON main.readingPassage WHEN NEW.entryID IS NOT NULL BEGIN
                INSERT INTO temp.recentEntryUse SELECT \(Self.use("NEW")) WHERE NEW.readingID > \(Self.moved);
                INSERT INTO main.entryUse SELECT \(Self.use("NEW")) WHERE NEW.readingID <= \(Self.moved);
            END;
            CREATE TEMP TRIGGER entryUse_update AFTER UPDATE OF entryID, part ON main.readingPassage BEGIN
                DELETE FROM temp.recentEntryUse WHERE entryID = OLD.entryID AND isBehind = (OLD.part = \(TextReading.Part.elsewhere.rawValue))
                    AND readingID = OLD.readingID AND position = OLD.position;
                DELETE FROM main.entryUse WHERE entryID = OLD.entryID AND isBehind = (OLD.part = \(TextReading.Part.elsewhere.rawValue))
                    AND readingID = OLD.readingID AND position = OLD.position;
                INSERT INTO temp.recentEntryUse SELECT \(Self.use("NEW")) WHERE NEW.entryID IS NOT NULL AND NEW.readingID > \(Self.moved);
                INSERT INTO main.entryUse SELECT \(Self.use("NEW")) WHERE NEW.entryID IS NOT NULL AND NEW.readingID <= \(Self.moved);
            END;
            CREATE TEMP TRIGGER entryUse_delete AFTER DELETE ON main.readingPassage WHEN OLD.entryID IS NOT NULL BEGIN
                DELETE FROM temp.recentEntryUse WHERE entryID = OLD.entryID AND isBehind = (OLD.part = \(TextReading.Part.elsewhere.rawValue))
                    AND readingID = OLD.readingID AND position = OLD.position;
                DELETE FROM main.entryUse WHERE entryID = OLD.entryID AND isBehind = (OLD.part = \(TextReading.Part.elsewhere.rawValue))
                    AND readingID = OLD.readingID AND position = OLD.position;
            END;
            """
        )
    }

    /// The two tables that hold the uses, each of `entryID`, `isBehind`, `readingID` and
    /// `position`. A query joins each on its own, as one arm of a `UNION ALL`: joined to a
    /// view of both, SQLite cannot take the entry into the view and reads every use.
    static let parts = ["main.entryUse", "temp.recentEntryUse"]

    /// One `SELECT` for each part, joined by `UNION ALL`; `select` names the part `use`.
    static func eachPart(_ select: (_ part: String) -> String) -> String {
        parts.map(select).joined(separator: "\nUNION ALL\n")
    }

    /// Moves the uses in memory into the table, once they are a tenth as many as it holds.
    /// The caller's transaction holds the change.
    func moveIfDue() throws {
        let recent = try database.query("SELECT COUNT(*) FROM temp.recentEntryUse", map: { Int($0.integer(0)) }).first ?? 0
        let moved = try movedCount ?? database.query("SELECT COUNT(*) FROM main.entryUse", map: { Int($0.integer(0)) }).first ?? 0
        movedCount = moved
        guard recent > 0, recent * Self.sizeRatio >= moved else { return }
        try database.run(
            """
            INSERT INTO main.entryUse SELECT * FROM temp.recentEntryUse ORDER BY entryID, isBehind, readingID DESC, position
            ON CONFLICT DO NOTHING
            """
        )
        try database.run("DELETE FROM temp.recentEntryUse")
        try database.run(
            """
            INSERT INTO main.property (name, value) VALUES (?1, (SELECT CAST(COALESCE(MAX(readingID), 0) AS TEXT) FROM main.readingPassage))
            ON CONFLICT (name) DO UPDATE SET value = excluded.value
            """,
            Self.property
        )
        movedCount = moved + recent
    }

    /// Takes note that readings were deleted: no reading after the newest left counts as
    /// moved, so that a new reading that takes a deleted one's identifier is among the recent.
    func readingsWereDeleted() throws {
        try database.run(
            """
            UPDATE main.property SET value = (SELECT CAST(COALESCE(MAX(id), 0) AS TEXT) FROM main.reading)
            WHERE name = ?1 AND CAST(value AS INTEGER) > (SELECT COALESCE(MAX(id), 0) FROM main.reading)
            """,
            Self.property
        )
        forget()
    }

    /// Counts the table again when it is next needed: after uses were deleted, or a change
    /// that moved them was undone.
    func forget() {
        movedCount = nil
    }
}
