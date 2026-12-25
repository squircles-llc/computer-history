import Foundation
import SQLite3

nonisolated struct SQLiteError: Error, CustomStringConvertible {
    let code: Int32
    let message: String

    var description: String { "SQLite error \(code): \(message)" }
}

/// A value that can be bound to a statement parameter.
nonisolated protocol SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32
}

private nonisolated let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

nonisolated extension Int64: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 { sqlite3_bind_int64(statement, index, self) }
}

nonisolated extension Int: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 { sqlite3_bind_int64(statement, index, Int64(self)) }
}

nonisolated extension Bool: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 { sqlite3_bind_int64(statement, index, self ? 1 : 0) }
}

nonisolated extension Double: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 { sqlite3_bind_double(statement, index, self) }
}

nonisolated extension Date: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 {
        sqlite3_bind_double(statement, index, timeIntervalSince1970)
    }
}

nonisolated extension String: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 {
        sqlite3_bind_text(statement, index, self, -1, transientDestructor)
    }
}

nonisolated extension Data: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 {
        withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transientDestructor) }
    }
}

/// A UUID is stored as its 16 bytes.
nonisolated extension UUID: SQLiteBindable {
    func bind(to statement: OpaquePointer, at index: Int32) -> Int32 {
        withUnsafeBytes(of: uuid) { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transientDestructor) }
    }
}

/// Read access to the current row of a stepping statement.
nonisolated struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    func bool(_ column: Int32) -> Bool { sqlite3_column_int64(statement, column) != 0 }
    func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
    func date(_ column: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, column)) }

    func text(_ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    func optionalText(_ column: Int32) -> String? {
        isNull(column) ? nil : text(column)
    }

    func optionalInteger(_ column: Int32) -> Int64? {
        isNull(column) ? nil : integer(column)
    }

    func data(_ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }

    /// A UUID stored as its 16 bytes; `nil` for anything else.
    func uuid(_ column: Int32) -> UUID? {
        let bytes = data(column)
        guard bytes.count == 16 else { return nil }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

/// One call of a function that the app defines for its statements (`SQLiteDatabase.define`):
/// the values it was given, and the way to answer.
nonisolated struct SQLiteFunctionCall {
    fileprivate let context: OpaquePointer
    fileprivate let arguments: UnsafeMutablePointer<OpaquePointer?>

    func isNull(_ argument: Int) -> Bool { sqlite3_value_type(arguments[argument]) == SQLITE_NULL }
    func integer(_ argument: Int) -> Int64 { sqlite3_value_int64(arguments[argument]) }
    func double(_ argument: Int) -> Double { sqlite3_value_double(arguments[argument]) }
    /// The bytes of the value, where SQLite holds them.
    func withBytes<T>(_ argument: Int, _ body: (UnsafeRawBufferPointer) -> T) -> T {
        let bytes = sqlite3_value_blob(arguments[argument])
        return body(UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(arguments[argument]))))
    }
    /// The value as text; `nil` when it is null.
    func text(_ argument: Int) -> String? {
        sqlite3_value_text(arguments[argument]).map { String(cString: $0) }
    }

    /// Answers with text in UTF-8, which SQLite copies.
    func answer(text: UnsafeRawBufferPointer) {
        // No bytes at no address would be no value.
        if text.isEmpty { return sqlite3_result_text64(context, "", 0, transientDestructor, UInt8(SQLITE_UTF8)) }
        sqlite3_result_text64(context, text.baseAddress, UInt64(text.count), transientDestructor, UInt8(SQLITE_UTF8))
    }

    /// Answers with bytes, which SQLite copies.
    func answer(blob: UnsafeRawBufferPointer) {
        // No bytes at no address would be no value.
        if blob.isEmpty { sqlite3_result_zeroblob(context, 0) } else { sqlite3_result_blob64(context, blob.baseAddress, UInt64(blob.count), transientDestructor) }
    }

    func answerNull() { sqlite3_result_null(context) }
    func answer(_ value: Int64) { sqlite3_result_int64(context, value) }
    func answer(double value: Double) { sqlite3_result_double(context, value) }

    /// Answers with a string, or null for `nil`.
    func answer(_ string: String?) {
        guard var text = string else { return answerNull() }
        text.withUTF8 { answer(text: UnsafeRawBufferPointer($0)) }
    }

    /// Fails the statement that called the function.
    func fail(_ message: String) { sqlite3_result_error(context, message, -1) }
}

/// Holds the body of a function for as long as the connection has the function.
private nonisolated final class SQLiteFunctionBody {
    let body: (SQLiteFunctionCall) -> Void
    init(_ body: @escaping (SQLiteFunctionCall) -> Void) { self.body = body }
}

/// A thin wrapper over one SQLite connection. Not thread-safe; its owner serializes access.
nonisolated final class SQLiteDatabase {
    private let handle: OpaquePointer

    /// Rows changed by the last statement, excluding triggers and cascading deletes.
    var changedRowCount: Int { Int(sqlite3_changes(handle)) }
    private var preparedStatements: [String: OpaquePointer] = [:]
    /// How many pages the log of writes held after the last commit. A checkpoint that moves
    /// every page into the database file lets the next commit begin the log anew.
    private(set) var logPageCount = 0
    /// Gives the statement to run for one that is asked for, when they can differ.
    var statement: ((String) throws -> String)?
    private var allows: ((Step) -> Bool)?

    /// Told once, with the reason, each time a transaction was undone, before anything else
    /// can begin one. SQLite can undo a transaction by itself when any statement fails, also
    /// one that only reads (`SQLITE_FULL`, `SQLITE_IOERR`), and then goes on without one.
    var whenUndone: ((any Error) -> Void)?
    /// Set by SQLite while it undoes a transaction, when no statement may run.
    private var isUndone = false

    convenience init(url: URL) throws {
        try self.init(filename: url.path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
    }

    /// Inspects an existing library under its folder lock. Even closing a
    /// writable connection can checkpoint the log of a library we must refuse.
    static func open(at url: URL, checking check: (SQLiteDatabase) throws -> Void) throws -> SQLiteDatabase {
        func exists(_ path: String) throws -> Bool {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: path)
                return true
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return false
            }
        }
        guard try exists(url.path) else { return try SQLiteDatabase(url: url) }
        let log = url.path + "-wal"
        let journal = url.path + "-journal"
        if try !exists(log), try !exists(journal) {
            // A plain read-only open can fail if a clean shutdown removed
            // the log. Only this app writes the database and the folder lock
            // excludes other copies of the app. Check again for a log in
            // case an outside connection opened the file in the meantime.
            let uri = url.appending(queryItems: [URLQueryItem(name: "immutable", value: "1")])
            let result = Result { try check(SQLiteDatabase(filename: uri.absoluteString, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)) }
            if try !exists(log), try !exists(journal) {
                try result.get()
                return try SQLiteDatabase(url: url)
            }
        }
        do {
            // SQLite must include any committed pages still in the log.
            try check(SQLiteDatabase(filename: url.path, flags: SQLITE_OPEN_READONLY))
        } catch let error as SQLiteError where error.code & 0xff == SQLITE_READONLY {
            // SQLite needs a writer to undo an interrupted transaction in
            // rollback mode. Check the restored database before any other work.
            guard try exists(journal), try !exists(log) else { throw error }
            let restored = try SQLiteDatabase(url: url)
            try check(restored)
            return restored
        }
        return try SQLiteDatabase(url: url)
    }

    private init(filename: String, flags: Int32) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(filename, &handle, flags | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            sqlite3_close(handle)
            throw SQLiteError(code: code, message: message)
        }
        self.handle = handle
        // SQLite tells the size of the log after each commit. Taking this in place of its
        // own checkpoint at a fixed size leaves the time of a checkpoint to the owner
        // (`checkpoint()`), who may have other files to bring to the disk with it.
        sqlite3_wal_hook(handle, { context, _, _, pageCount in
            Unmanaged<SQLiteDatabase>.fromOpaque(context!).takeUnretainedValue().logPageCount = Int(pageCount)
            return SQLITE_OK
        }, Unmanaged.passUnretained(self).toOpaque())
        sqlite3_rollback_hook(handle, { context in
            Unmanaged<SQLiteDatabase>.fromOpaque(context!).takeUnretainedValue().isUndone = true
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    deinit {
        for statement in preparedStatements.values { sqlite3_finalize(statement) }
        sqlite3_close(handle)
    }

    /// How many pages the connection has written out of its cache since it was opened:
    /// what its commits put into the log of writes.
    var writtenPageCount: Int {
        var (current, highest): (Int32, Int32) = (0, 0)
        sqlite3_db_status(handle, SQLITE_DBSTATUS_CACHE_WRITE, &current, &highest, 0)
        return Int(current)
    }

    /// How many pages the connection has asked its cache for since it was opened, and how
    /// many of them the cache did not hold and were read from the file.
    var readPageCounts: (asked: Int, fromFile: Int) {
        var (hits, misses, highest): (Int32, Int32, Int32) = (0, 0, 0)
        sqlite3_db_status(handle, SQLITE_DBSTATUS_CACHE_HIT, &hits, &highest, 0)
        sqlite3_db_status(handle, SQLITE_DBSTATUS_CACHE_MISS, &misses, &highest, 0)
        return (Int(hits) + Int(misses), Int(misses))
    }

    /// The identifier of the row that the last INSERT made.
    var lastInsertedRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    /// Runs one or more statements that take no parameters and return no rows.
    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    /// Runs a statement that returns no rows.
    func run(_ sql: String, _ bindings: (any SQLiteBindable)?...) throws {
        let statement = try prepare(sql, bindings)
        defer { finish(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else { throw failure(code) }
    }

    /// Runs a query and maps each row.
    func query<T>(_ sql: String, _ bindings: [(any SQLiteBindable)?] = [], map: (SQLiteRow) -> T) throws -> [T] {
        let statement = try prepare(sql, bindings)
        defer { finish(statement) }
        var results: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                results.append(map(SQLiteRow(statement: statement)))
            } else if code == SQLITE_DONE {
                return results
            } else {
                throw failure(code)
            }
        }
    }

    /// Read several statements against the same snapshot. A pending write
    /// transaction already supplies one and must keep its uncommitted changes.
    func readSnapshot<T>(_ body: () throws -> T) throws -> T {
        guard isAutocommit else { return try body() }
        return try transaction(begin: "BEGIN DEFERRED", body)
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try transaction(begin: "BEGIN IMMEDIATE", body)
    }

    private func transaction<T>(begin: String, _ body: () throws -> T) throws -> T {
        try execute(begin)
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try rollBack(because: error)
            throw error
        }
    }

    /// Undoes the transaction under way, if SQLite has not done it.
    func rollBack(because reason: any Error) throws {
        guard !isAutocommit else { return }
        try execute("ROLLBACK")
        tellIfUndone(because: reason)
    }

    private func tellIfUndone(because reason: any Error) {
        guard isUndone else { return }
        isUndone = false
        whenUndone?(reason)
    }

    /// Gives the connection's statements a function of the app's own. The body may run
    /// statements of its own on the connection, to read.
    func define(function name: String, argumentCount: Int32, _ body: @escaping (SQLiteFunctionCall) -> Void) throws {
        try check(sqlite3_create_function_v2(
            handle, name, argumentCount, SQLITE_UTF8, Unmanaged.passRetained(SQLiteFunctionBody(body)).toOpaque(),
            { context, _, arguments in
                guard let context, let arguments else { return }
                let held = Unmanaged<SQLiteFunctionBody>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue()
                held.body(SQLiteFunctionCall(context: context, arguments: arguments))
            },
            nil, nil,
            { held in held.map { Unmanaged<SQLiteFunctionBody>.fromOpaque($0).release() } }
        ))
    }

    /// A step that a statement takes, as SQLite tells of it while it compiles the statement:
    /// an action (`SQLITE_READ` and the others) and what it is done to.
    struct Step {
        let action: Int32
        fileprivate let texts: (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?)

        /// The table, when one is read.
        var first: String? { texts.0.map { String(cString: $0) } }
        /// The column, when one is read; empty when the statement takes none of the table's.
        var second: String? { texts.1.map { String(cString: $0) } }
        var database: String? { texts.2.map { String(cString: $0) } }
        /// The view, trigger or named subquery that takes the step.
        var reader: String? { texts.3.map { String(cString: $0) } }
    }

    /// Has `allows` asked of each step of every statement compiled from now on. A statement
    /// with a step that is not allowed fails.
    func authorize(_ allows: @escaping (Step) -> Bool) {
        self.allows = allows
        sqlite3_set_authorizer(handle, { context, action, first, second, database, reader in
            let connection = Unmanaged<SQLiteDatabase>.fromOpaque(context!).takeUnretainedValue()
            return connection.allows?(Step(action: action, texts: (first, second, database, reader))) == false ? SQLITE_DENY : SQLITE_OK
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    var isAutocommit: Bool { sqlite3_get_autocommit(handle) != 0 }

    /// A full checkpoint syncs the database before an irreversible file removal.
    /// Truncating also releases the space of the log after a large deletion.
    enum Checkpoint {
        case passive, full, truncate
    }

    /// Returns whether every page of the log was moved.
    @discardableResult
    func checkpoint(_ checkpoint: Checkpoint = .passive) throws -> Bool {
        var (logged, moved): (Int32, Int32) = (0, 0)
        let mode: Int32 = switch checkpoint {
        case .passive: SQLITE_CHECKPOINT_PASSIVE
        case .full: SQLITE_CHECKPOINT_FULL
        case .truncate: SQLITE_CHECKPOINT_TRUNCATE
        }
        let code = sqlite3_wal_checkpoint_v2(handle, "main", mode, &logged, &moved)
        // A reader that held on past the busy wait leaves part of the log for later.
        guard code == SQLITE_OK || code == SQLITE_BUSY else { throw failure(code) }
        guard code == SQLITE_OK else { return false }
        if moved == logged { logPageCount = 0 }
        return moved == logged
    }

    private func prepare(_ asked: String, _ bindings: [(any SQLiteBindable)?]) throws -> OpaquePointer {
        let sql = try self.statement?(asked) ?? asked
        let statement: OpaquePointer
        if let cached = preparedStatements[sql] {
            statement = cached
        } else {
            var prepared: OpaquePointer?
            try check(sqlite3_prepare_v2(handle, sql, -1, &prepared, nil))
            statement = prepared!
            preparedStatements[sql] = statement
        }
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let code = binding?.bind(to: statement, at: index) ?? sqlite3_bind_null(statement, index)
            guard code == SQLITE_OK else {
                defer { sqlite3_clear_bindings(statement) }
                throw failure(code)
            }
        }
        return statement
    }

    /// Makes a statement ready for its next use. The values it was given go now: a statement
    /// that is kept would hold a text in memory until then, also one that has been deleted.
    private func finish(_ statement: OpaquePointer) {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }

    #if DEBUG || TESTABLE_BUILD
    /// Lets go of the statements prepared so far, so that `preparedPlans()` gives those
    /// prepared from now on.
    func forgetPreparedStatements() {
        for statement in preparedStatements.values { sqlite3_finalize(statement) }
        preparedStatements = [:]
    }

    /// The statements prepared and kept, each with the values it holds in place of its parameters.
    func heldStatements() -> [String] {
        preparedStatements.values.compactMap { statement in
            sqlite3_expanded_sql(statement).map { text in
                defer { sqlite3_free(text) }
                return String(cString: text)
            }
        }
    }

    /// The statements this connection has prepared and kept, each with the plan SQLite chose
    /// for it, or the error that planning it again gave (as when it read a temporary table that
    /// is gone), for tests that check plans.
    func preparedPlans() -> [(sql: String, plan: Result<[String], any Error>)] {
        preparedStatements.keys.filter { !$0.hasPrefix("EXPLAIN QUERY PLAN ") }.sorted().map { sql in
            (sql, Result { try query("EXPLAIN QUERY PLAN " + sql) { $0.text(3) } })
        }
    }
    #endif

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw failure(code) }
    }

    /// The error of the call that just failed, which can have undone the transaction.
    private func failure(_ code: Int32) -> SQLiteError {
        let error = SQLiteError(code: code, message: String(cString: sqlite3_errmsg(handle)))
        tellIfUndone(because: error)
        return error
    }
}
