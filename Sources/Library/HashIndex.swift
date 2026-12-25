import Foundation

/// How the rows of a table are found by their hash, which is how the library keeps a
/// passage, a reading and a picture once.
///
/// A hash falls anywhere among the others, so each new row in an ordinary index changes a
/// page of its own, and a page changed is a page written. The index is therefore in two
/// parts, as in a log-structured merge tree (O'Neil and others, 1996): the hashes of the
/// newest rows are in memory, and the others in a table by hash (`<table>Hash`). When the
/// part in memory holds a tenth as many as the table, a size ratio of 10 as in LevelDB and
/// RocksDB, its hashes are moved into the table in their order, in one transaction, so that
/// each page of the table is written once for all the rows that fall on it. The part in
/// memory needs no file: it is the rows after the last one moved (`property`), read again
/// when the library is opened.
///
/// No constraint of the database keeps a hash to one row: a constraint is an index, with
/// the cost this one avoids. The library keeps it instead, by looking before it stores,
/// which holds while the library is its folder's only writer (`LibraryLock`). Were two
/// rows to hold one hash all the same, the index gives the first of them and stays whole.
nonisolated final class HashIndex {
    /// The table of the rows: `id` and `hash`.
    let table: String
    private unowned let database: SQLiteDatabase
    /// The rows after `moved`, by hash; `nil` until read, and after a change was undone.
    private var recent: [Data: Int64]?
    /// How many rows the table by hash holds.
    private var movedCount = 0

    /// How many times as many rows the table by hash holds as the part in memory may.
    private static let sizeRatio = 10

    private var hashes: String { "\(table)Hash" }
    private var property: String { "\(table)HashRow" }

    /// - Parameter database: The library's connection, which must outlive this object.
    init(table: String, database: SQLiteDatabase) {
        self.table = table
        self.database = database
    }

    /// The last row whose hash is in the table by hash.
    private func moved() throws -> Int64 {
        // It says only how the index is kept, so it is read for an agent's call too.
        try Library.$hiddenApps.withValue(nil) {
            try database.query("SELECT value FROM property WHERE name = ?", [property], map: { Int64($0.text(0)) ?? 0 }).first ?? 0
        }
    }

    private func loaded() throws -> [Data: Int64] {
        if let recent { return recent }
        var rows: [Data: Int64] = [:]
        // Newest first, so that the first row of a hash is the one kept.
        _ = try database.query("SELECT hash, id FROM \(table) WHERE id > ? ORDER BY id DESC", [try moved()]) { rows[$0.data(0)] = $0.integer(1) }
        movedCount = try database.query("SELECT COUNT(*) FROM \(hashes)", map: { Int($0.integer(0)) }).first ?? 0
        recent = rows
        return rows
    }

    /// The row with a hash.
    func row(withHash hash: Data) throws -> Int64? {
        if let row = try loaded()[hash] { return row }
        return try database.query("SELECT id FROM \(hashes) WHERE hash = ?", [hash], map: { $0.integer(0) }).first
    }

    /// Takes in a row that was just stored.
    func add(row: Int64, hash: Data) throws {
        _ = try loaded()
        recent?[hash] = row
    }

    /// Moves the hashes in memory into the table, once they are a tenth as many as it
    /// holds. The caller's transaction holds the change.
    func moveIfDue() throws {
        let rows = try loaded()
        guard !rows.isEmpty, rows.count * Self.sizeRatio >= movedCount else { return }
        try database.run(
            "INSERT INTO \(hashes) (hash, id) SELECT hash, id FROM \(table) WHERE id > ? ORDER BY hash, id ON CONFLICT (hash) DO NOTHING", try moved()
        )
        try database.run(
            "INSERT INTO property (name, value) VALUES (?1, (SELECT CAST(COALESCE(MAX(id), 0) AS TEXT) FROM \(table))) ON CONFLICT (name) DO UPDATE SET value = excluded.value",
            property
        )
        movedCount += rows.count
        recent = [:]
    }

    /// Takes note that rows were deleted; a trigger took their hashes out of the table.
    func rowsWereDeleted() throws {
        // A table that does not count on gives a deleted last row's identifier again: no
        // row after the newest left is in the table by hash.
        try database.run(
            "UPDATE property SET value = (SELECT CAST(COALESCE(MAX(id), 0) AS TEXT) FROM \(table)) WHERE name = ?1 AND CAST(value AS INTEGER) > (SELECT COALESCE(MAX(id), 0) FROM \(table))",
            property
        )
        forget()
    }

    /// Takes note that these rows were deleted from a table that never gives an identifier again; a trigger took their
    /// hashes out of the table by hash. What is in memory of the others stays.
    func rowsWereDeleted(_ rows: [(row: Int64, hash: Data)]) {
        for (row, hash) in rows where recent?[hash] == row { recent?[hash] = nil }
    }

    /// Reads the part in memory again when it is next needed: after rows were deleted, or
    /// a change that stored rows was undone.
    func forget() {
        recent = nil
    }
}
