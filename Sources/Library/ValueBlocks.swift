import Foundation

/// The values of a library that are kept in blocks, read and written through its connection.
///
/// A value is stored in a table of its own, by its row (`BlockedColumn.recent`). Once that
/// table holds a block's worth (`ValueBlock.size`), the oldest of its values are packed:
/// they go into one row of the table of blocks, compressed together, and leave the first
/// table. Rows get growing identifiers and are packed in their order, so a block holds
/// the values of the rows from its first to the next block's first, and a value is found
/// by its row alone. A statement reads a value with the column's function, which looks
/// among the new values and then in the row's block, and fails when the row has no value.
/// When rows are deleted, their values are taken out of the blocks in the same
/// transaction, so nothing deleted stays stored.
nonisolated final class ValueBlocks {
    private unowned let database: SQLiteDatabase
    /// What is held in memory of each column's blocks, by the name of their table.
    private var held: [String: Held] = [:]

    /// What is held in memory of one column's blocks.
    private final class Held {
        let column: BlockedColumn
        /// The statements that read a new value, a block and some blocks, written out once.
        let recentQuery: String
        let blockQuery: String
        let blocksQuery: String
        /// Whether `firstRows` and `lastRow` are as the database has them.
        var isRead = false
        /// The first rows of the blocks, in order.
        var firstRows: [Int64] = []
        /// The last row whose value is in a block: the value of a row after it is new.
        var lastRow: Int64 = .min
        /// The blocks read last, opened, by first row: a statement that reads the values
        /// of neighbouring rows opens their block once.
        var opened: [Int64: Opened] = [:]
        var readCount = 0

        init(column: BlockedColumn) {
            self.column = column
            recentQuery = "SELECT \(column.value) FROM \(column.recent) WHERE id = ?"
            blockQuery = "SELECT data FROM \(column.blocks) WHERE firstID = ?"
            blocksQuery = "SELECT firstID, data FROM \(column.blocks) WHERE firstID IN (SELECT value FROM json_each(?))"
        }

        func forget() {
            isRead = false
            firstRows = []
            lastRow = .min
            opened = [:]
        }
    }

    /// An opened block, and when it was last read, as a count of reads.
    private final class Opened {
        let block: ValueBlock
        var lastRead: Int

        init(block: ValueBlock, lastRead: Int) {
            self.block = block
            self.lastRead = lastRead
        }
    }

    /// How many opened blocks of a column are held: about 4 MB of values.
    private static let openedLimit = 64

    /// A first row has no block, or a row has no value in a column where every row has
    /// one: the library is damaged, or the row is not there.
    struct MissingValue: Error, CustomStringConvertible {
        let table: String
        let row: Int64

        var description: String { "Row \(row) has nothing in \(table)." }
    }

    /// - Parameter database: The library's connection, which must outlive this object.
    init(database: SQLiteDatabase, columns: [BlockedColumn]) throws {
        self.database = database
        for column in columns {
            let held = Held(column: column)
            self.held[column.blocks] = held
            try database.define(function: column.function, argumentCount: 1) { [weak self] call in
                guard !call.isNull(0) else { return call.answerNull() }
                guard let self else { return call.fail("The library's blocks are closed.") }
                let row = call.integer(0)
                do {
                    let answered: Void? = try self.withValue(of: held, row: row) { column.isText ? call.answer(text: $0) : call.answer(blob: $0) }
                    if answered == nil {
                        if column.isOptional { call.answerNull() } else { throw MissingValue(table: column.recent, row: row) }
                    }
                } catch {
                    call.fail("The \(column.value) of row \(row) could not be read: \(error)")
                }
            }
        }
    }

    /// Gives `body` the bytes of the value of a row; `nil` when the row has none.
    private func withValue<T>(of held: Held, row: Int64, _ body: (UnsafeRawBufferPointer) -> T) throws -> T? {
        if !held.isRead { try read(held) }
        guard row <= held.lastRow else {
            return try database.query(held.recentQuery, [row], map: { $0.data(0) }).first.map { $0.withUnsafeBytes(body) }
        }
        guard let first = Self.last(in: held.firstRows, atOrBefore: row) else { return nil }
        if let opened = held.opened[first] {
            held.readCount += 1
            opened.lastRead = held.readCount
            return opened.block.withValue(ofRow: row, body)
        }
        let block = try block(of: held, first: first)
        hold(block, first: first, in: held)
        return block.withValue(ofRow: row, body)
    }

    /// The values of some rows, each made by `make` from its bytes; a row that has no
    /// value is left out.
    ///
    /// For a read of many rows at once, such as a search's. The blocks that are not open
    /// are read from the database and then opened side by side on the processor's cores,
    /// since each is decompressed by itself; a statement that asks for the same rows one
    /// by one through the column's function opens them one after the other.
    func values<T>(of column: BlockedColumn, rows: Set<Int64>, _ make: (UnsafeRawBufferPointer) -> T) throws -> [Int64: T] {
        let held = try state(of: column)
        var found: [Int64: T] = [:]
        found.reserveCapacity(rows.count)
        var rowsByBlock: [Int64: [Int64]] = [:]
        for row in rows {
            if row > held.lastRow {
                if let value = try database.query(held.recentQuery, [row], map: { $0.data(0) }).first { found[row] = value.withUnsafeBytes(make) }
            } else if let first = Self.last(in: held.firstRows, atOrBefore: row) {
                rowsByBlock[first, default: []].append(row)
            }
        }
        let asked = rowsByBlock.keys.filter { held.opened[$0] == nil }
        // One statement reads all of them.
        var closed: [Int64] = []
        var packed: [Data] = []
        _ = try database.query(held.blocksQuery, ["[\(asked.map(String.init).joined(separator: ","))]"]) {
            closed.append($0.integer(0))
            packed.append($0.data(1))
        }
        guard closed.count == asked.count else {
            throw MissingValue(table: column.blocks, row: Set(asked).subtracting(closed).min() ?? 0)
        }
        let toOpen = packed
        var newlyOpened = [ValueBlock?](repeating: nil, count: closed.count)
        newlyOpened.withUnsafeMutableBufferPointer { blocks in
            // Each pass writes the one place that is its own.
            nonisolated(unsafe) let blocks = blocks
            DispatchQueue.concurrentPerform(iterations: closed.count) { index in blocks[index] = try? ValueBlock(data: toOpen[index]) }
        }
        // More blocks may have been opened than are held, so the values are read from
        // these and not from what is held.
        var blocks: [Int64: ValueBlock] = [:]
        for (index, first) in closed.enumerated() {
            guard let block = newlyOpened[index] else { throw ValueBlock.FormatError.damaged }
            blocks[first] = block
        }
        for (first, rows) in rowsByBlock {
            if let opened = held.opened[first] {
                held.readCount += 1
                opened.lastRead = held.readCount
            }
            guard let block = blocks[first] ?? held.opened[first]?.block else { continue }
            for row in rows { found[row] = block.withValue(ofRow: row, make) }
        }
        for (first, block) in blocks { hold(block, first: first, in: held) }
        return found
    }

    /// Holds a block that was just opened, in place of the one read longest ago when as
    /// many as may be are held.
    private func hold(_ block: ValueBlock, first: Int64, in held: Held) {
        held.readCount += 1
        if held.opened.count >= Self.openedLimit, let oldest = held.opened.min(by: { $0.value.lastRead < $1.value.lastRead }) {
            held.opened[oldest.key] = nil
        }
        held.opened[first] = Opened(block: block, lastRead: held.readCount)
    }

    private func block(of held: Held, first: Int64) throws -> ValueBlock {
        guard let data = try database.query(held.blockQuery, [first], map: { $0.data(0) }).first else {
            throw MissingValue(table: held.column.blocks, row: first)
        }
        return try ValueBlock(data: data)
    }

    /// Reads where a column's blocks begin and end.
    private func read(_ held: Held) throws {
        held.firstRows = try database.query("SELECT firstID FROM \(held.column.blocks) ORDER BY firstID") { $0.integer(0) }
        held.lastRow = try held.firstRows.last.map { try block(of: held, first: $0) }?.rows.last ?? .min
        held.isRead = true
    }

    private func state(of column: BlockedColumn) throws -> Held {
        guard let held = held[column.blocks] else { preconditionFailure("\(column.blocks) is not a column of these blocks.") }
        if !held.isRead { try read(held) }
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
            let held = try state(of: column)
            held.firstRows.append(first)
            held.lastRow = last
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
        let firsts = try state(of: column).firstRows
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
        for held in held.values { held.forget() }
    }
}
