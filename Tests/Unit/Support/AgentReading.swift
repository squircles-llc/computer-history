import Foundation
import Testing
@testable import App

/// What an agent reads while apps are excluded.
nonisolated extension Library {
    func search(_ query: SearchQuery, limit: Int = 300, hiding apps: Set<String>) async throws -> [SearchResult] {
        try await Self.$hiddenApps.withValue(ExcludedApps(apps)) { try await search(query, limit: limit) }
    }

    func passage(hash: Data, hiding apps: Set<String>) async throws -> PassageRecord? {
        try await Self.$hiddenApps.withValue(ExcludedApps(apps)) { try await passage(hash: hash) }
    }
}

extension Library {
    /// The connection of the library itself, with the rules its statements go by.
    func testDatabase() throws -> SQLiteDatabase { try #require(Mirror(reflecting: self).descendant("database") as? SQLiteDatabase) }

    /// The SQL of every statement the library has prepared so far.
    func preparedStatements() throws -> Set<String> {
        Set(try #require(Mirror(reflecting: testDatabase()).descendant("preparedStatements") as? [String: OpaquePointer]).keys)
    }
}

/// The answers of the tools, read back.
nonisolated extension AgentTools {
    private func answer(_ name: String, _ arguments: [String: JSONValue] = [:]) async throws -> JSONValue {
        let result = await call(name, arguments: arguments)
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        guard result["isError"] != true else { throw Refusal(text) }
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func search(_ arguments: [String: JSONValue]) async throws -> JSONValue { try await answer("search", arguments) }
    func timeline(_ arguments: [String: JSONValue]) async throws -> JSONValue { try await answer("timeline", arguments) }
    func moment(_ arguments: [String: JSONValue]) async throws -> JSONValue { try await answer("moment", arguments) }
    func listPeople() async throws -> JSONValue { try await answer("people") }
    func devices() async throws -> JSONValue { try await answer("devices") }
}
