import Foundation
import Testing
@testable import App

/// The spans that hold a time, found by the tree of spans by time: open spans, spans that
/// end later, spans that end within the tree's rounding of a time, and deleted spans.
@Suite(.temporaryFolder)
struct SpanTimeTests {
    @Test(.timeLimit(.minutes(1))) func theSpansThatHoldATimeAreFound() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SpanTimeTests-\(UUID().uuidString)"))
        let library = try Library(location: location, commitInterval: nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        let deviceID = try await library.deviceID(identifier: "TEST", model: "Test1,1")
        // A recent time, where the tree's 32-bit bounds are 128 s apart.
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func span(_ from: TimeInterval, _ to: TimeInterval?) async throws -> Int64 {
            try await library.insert(SpanRecord(
                kind: "test", deviceID: deviceID, startDate: start.addingTimeInterval(from), endDate: to.map { start.addingTimeInterval($0) },
                resolution: 0, identifier: nil, value: "{}", source: "test"
            ))
        }
        func held(at time: TimeInterval) async throws -> [Int64] {
            try await library.spans(from: start.addingTimeInterval(time), to: start.addingTimeInterval(time)).compactMap(\.id)
        }
        let before = try await span(0, 10)
        let after = try await span(11, 20)
        let open = try await span(5, nil)
        try await library.commit()
        #expect(try await held(at: 10.5) == [open])
        #expect(try await held(at: 9.999) == [before, open])
        #expect(try await held(at: 10) == [open])
        #expect(try await held(at: 11) == [open, after])
        #expect(try await held(at: -1).isEmpty)
        #expect(try await held(at: 100_000) == [open])

        try await library.endSpan(id: open, at: start.addingTimeInterval(15), resolution: 0)
        try await library.commit()
        #expect(try await held(at: 16) == [after])
        #expect(try await library.spans(from: start.addingTimeInterval(16), to: start.addingTimeInterval(30)).compactMap(\.id) == [after])

        try database.run("DELETE FROM span WHERE id = ?", after)
        #expect(try await held(at: 16).isEmpty)
        #expect(try database.query("SELECT COUNT(*) FROM spanTime") { $0.integer(0) } == [2])
    }
}
