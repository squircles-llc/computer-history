import Foundation

/// The values of a library that are kept in blocks, read and written through its connection.
///
/// A value is stored in a table of its own, by its row (`BlockedColumn.recent`). Once that
/// table holds a block's worth (`ValueBlock.size`), the oldest of its values are packed:
/// they go into one row of the table of blocks, compressed together, and leave the first
/// table. Rows get growing identifiers and are packed in their order, so a block holds
/// the values of the rows from its first to the next block's first, and a value is found
/// by its row alone. A statement reads a value with the column's function, which looks
/// among the new values and then in the row's block. When rows are deleted, their values
/// are taken out of the blocks in the same transaction, so nothing deleted stays stored.
nonisolated final class ValueBlocks {
    private unowned let database: SQLiteDatabase
    /// What is held in memory of each column's blocks, by the name of their table.
    private var held: [String: Held] = [:]

    /// What is held in memory of one column's blocks.
    private final class Held {
        /// The first rows of the blocks, in order.
        var firstRows: [Int64]
        /// The last row whose value is in a block: the value of a row after it is new.
        var lastRow: Int64
        /// The blocks read last, opened, by first row: a statement that reads the values
        /// of neighbouring rows opens their block once.
        var opened: [Int64: ValueBlock] = [:]
        /// When each opened block was last read, as a count of reads.
        var lastRead: [Int64: Int] = [:]
        var readCount = 0

        init(firstRows: [Int64], lastRow: Int64) {
            self.firstRows = firstRows
            self.lastRow = lastRow
        }
    }

    /// How many opened blocks of a column are held: about 4 MB of values.
    private static let openedLimit = 64

    /// - Parameter database: The library's connection, which must outlive this object.
    init(database: SQLiteDatabase, columns: [BlockedColumn]) throws {
        self.database = database
        for column in columns {
            try database.define(function: column.function, argumentCount: 1) { [weak self] call in
                guard !call.isNull(0) else { return call.answerNull() }
                guard let self else { return call.fail("The library's blocks are closed.") }
                do {
                    guard let value = try self.value(of: column, row: call.integer(0)) else { return call.answerNull() }
                    if column.isText { call.answer(text: value) } else { call.answer(blob: value) }
                } catch {
                    call.fail("The \(column.value) of row \(call.integer(0)) could not be read: \(error)")
                }
            }
        }
    }

    private func value(of column: BlockedColumn, row: Int64) throws -> Data? {
        let held = try held[column.blocks] ?? read(column)
        guard row <= held.lastRow else {
            return try database.query("SELECT \(column.value) FROM \(column.recent) WHERE id = ?", [row], map: { $0.data(0) }).first
        }
        guard let first = Self.last(in: held.firstRows, atOrBefore: row) else { return nil }
        held.readCount += 1
        held.lastRead[first] = held.readCount
        if let block = held.opened[first] { return block.value(ofRow: row) }
        guard let block = try block(of: column, first: first) else { return nil }
        if held.opened.count >= Self.openedLimit, let oldest = held.opened.keys.min(by: { held.lastRead[$0] ?? 0 < held.lastRead[$1] ?? 0 }) {
            held.opened[oldest] = nil
            held.lastRead[oldest] = nil
        }
        held.opened[first] = block
        return block.value(ofRow: row)
    }

    private func block(of column: BlockedColumn, first: Int64) throws -> ValueBlock? {
        try database.query("SELECT data FROM \(column.blocks) WHERE firstID = ?", [first], map: { $0.data(0) }).first.map(ValueBlock.init(data:))
    }

    /// Reads where a column's blocks begin and end.
    private func read(_ column: BlockedColumn) throws -> Held {
        let firstRows = try database.query("SELECT firstID FROM \(column.blocks) ORDER BY firstID") { $0.integer(0) }
        let lastRow = try firstRows.last.flatMap { try block(of: column, first: $0) }?.rows.max() ?? .min
        let held = Held(firstRows: firstRows, lastRow: lastRow)
        self.held[column.blocks] = held
        return held
    }

    /// The last of some rows in order that is at or before a row.
    private static func last(in rows: [Int64], atOrBefore row: Int64) -> Int64? {
        var (low, high) = (0, rows.count)
        while low < high {
            let middle = (low + high) / 2
            if rows[middle] <= row { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? rows[low - 1] : nil
    }

    /// Stores the value of a new row.
    static func insert(_ value: Data, of column: BlockedColumn, row: Int64, in database: SQLiteDatabase) throws {
        if column.isText {
            try database.run("INSERT INTO \(column.recent) (id, \(column.value)) VALUES (?, ?)", row, String(decoding: value, as: UTF8.self))
        } else {
            try database.run("INSERT INTO \(column.recent) (id, \(column.value)) VALUES (?, ?)", row, value)
        }
    }

    /// Packs the oldest of the new values, a block at a time, while they hold a block's
    /// worth. The caller's transaction holds the change.
    func pack(_ column: BlockedColumn) throws {
        var left = try database.query("SELECT SUM(LENGTH(CAST(\(column.value) AS BLOB))) FROM \(column.recent)") {
            Int($0.optionalInteger(0) ?? 0)
        }.first ?? 0
        while left >= ValueBlock.size {
            var values: [Int64: Data] = [:]
            var size = 0
            var last: Int64 = .min
            while size < ValueBlock.size {
                let rows = try database.query(
                    "SELECT id, \(column.value) FROM \(column.recent) WHERE id > ? ORDER BY id LIMIT \(Self.pageLength)", [last]
                ) { ($0.integer(0), $0.data(1)) }
                guard !rows.isEmpty else { break }
                for (identifier, value) in rows where size < ValueBlock.size {
                    values[identifier] = value
                    size += value.count
                    last = identifier
                }
            }
            guard let first = values.keys.min() else { return }
            held[column.blocks]?.firstRows.append(first)
            held[column.blocks]?.lastRow = last
            try database.run("INSERT INTO \(column.blocks) (firstID, data) VALUES (?, ?)", first, try ValueBlock(values: values).data)
            try database.run("DELETE FROM \(column.recent) WHERE id <= ?", last)
            left -= size
        }
    }

    /// How many values are read at once to fill a block.
    private static let pageLength = 128

    /// Takes out of the blocks the values of rows that were deleted. Their new values go
    /// with the rows, by the tables' constraint.
    func removeValues(of column: BlockedColumn, rows: [Int64]) throws {
        guard !rows.isEmpty else { return }
        let firsts = try (held[column.blocks] ?? read(column)).firstRows
        var gone: [Int64: [Int64]] = [:]
        for row in rows {
            if let first = Self.last(in: firsts, atOrBefore: row) { gone[first, default: []].append(row) }
        }
        for (first, rows) in gone.sorted(by: { $0.key < $1.key }) {
            guard let data = try database.query("SELECT data FROM \(column.blocks) WHERE firstID = ?", [first], map: { $0.data(0) }).first else { continue }
            let block = try ValueBlock(data: data)
            let left = block.removing(rows: rows)
            guard left.rows.count != block.rows.count else { continue }
            if left.isEmpty {
                try database.run("DELETE FROM \(column.blocks) WHERE firstID = ?", first)
            } else {
                try database.run("UPDATE \(column.blocks) SET data = ? WHERE firstID = ?", try left.data, first)
            }
        }
        forgetAll()
    }

    /// Forgets what is held of the blocks, after blocks were changed or the transaction
    /// that changed them was undone.
    func forgetAll() {
        held = [:]
    }
}
