import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder) struct SQLiteDatabaseTests {
    private struct Refused: SQLiteBindable {
        func bind(to statement: OpaquePointer, at index: Int32) -> Int32 { 21 }
    }

    /// A statement is kept for its next use without the values of the last, also after a failure.
    @Test func aKeptStatementHoldsNoValues() throws {
        try FileManager.default.createDirectory(at: TemporaryFolder.current, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(url: TemporaryFolder.current.appending(path: "values.sqlite"))
        try database.execute("CREATE TABLE note (id INTEGER PRIMARY KEY, text TEXT UNIQUE)")
        try database.run("INSERT INTO note (text) VALUES (?)", "quokka")
        #expect(throws: SQLiteError.self) { try database.run("INSERT INTO note (text) VALUES (?)", "quokka") }
        #expect(try database.query("SELECT id FROM note WHERE text = ?", ["quokka"]) { $0.integer(0) } == [1])
        #expect(throws: SQLiteError.self) { try database.query("SELECT id FROM note WHERE text = ? AND id = ?", ["quokka", Refused()]) { $0.integer(0) } }
        let held = database.heldStatements()
        #expect(held.count >= 3)
        #expect(!held.contains { $0.contains("quokka") })
    }
}
