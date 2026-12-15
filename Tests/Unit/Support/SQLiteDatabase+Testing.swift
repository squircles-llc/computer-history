@testable import App

extension SQLiteDatabase {
    /// A second connection to a library that the app's services also write, for a test to
    /// change the database under them. The app keeps one connection and gathers its changes
    /// into a transaction that holds the write lock until its commit, so a library a test
    /// writes beside is made with `commitInterval: .zero`: each change is committed on the
    /// library's next turn, and this connection waits up to 10 s for it instead of failing
    /// with "database is locked".
    static func beside(_ library: Library) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        try database.execute("PRAGMA busy_timeout = 10000")
        return database
    }
}

extension Library {
    /// The chunks that are being written or wait to be sealed. Their rows are always committed.
    nonisolated func unsealedChunks() throws -> [(id: Int64, relativePath: String)] {
        try SQLiteDatabase.beside(self).query("SELECT id, relativePath FROM chunk WHERE isSealed = 0") { ($0.integer(0), $0.text(1)) }
    }
}
