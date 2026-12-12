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
