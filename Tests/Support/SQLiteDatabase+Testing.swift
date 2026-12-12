@testable import App

extension SQLiteDatabase {
    /// A second connection to a library that the app's services also write, for a test to
    /// change the database under them. The app keeps one connection, so it never waits for
    /// another; this one waits up to 10 s for the services' transaction to end instead of
    /// failing with "database is locked".
    static func beside(_ library: Library) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        try database.execute("PRAGMA busy_timeout = 10000")
        return database
    }
}
