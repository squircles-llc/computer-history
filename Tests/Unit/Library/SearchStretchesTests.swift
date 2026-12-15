import Foundation
import Testing
@testable import App

/// A statement asks of each row whether its time is in one of a search's stretches, which can
/// be thousands, by a binary search. It must answer as a look at each stretch does.
@Suite(.temporaryFolder)
struct SearchStretchesTests {
    private func interval(_ start: Int, _ end: Int) -> DateInterval {
        DateInterval(start: Date(timeIntervalSince1970: Double(start)), end: Date(timeIntervalSince1970: Double(end)))
    }

    @Test func aRowIsComparedAsWithEachStretch() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let database = try SQLiteDatabase.beside(library)
        try SearchStretches.defineFunctions(in: database)
        func holds(_ condition: String, _ periods: [DateInterval]?, _ values: [Int]) throws -> Bool {
            try database.query("SELECT \(condition)", [SearchStretches.packed(periods)] + values.map(Double.init)) { $0.integer(0) == 1 }[0]
        }
        // Stretches of one moment, of some length, and with the smallest gaps.
        let stretches = [interval(2, 2), interval(4, 7), interval(8, 8), interval(9, 12), interval(16, 18)]
        for count in 0...stretches.count {
            let periods = Array(stretches.prefix(count))
            for date in 0...20 {
                let inside = periods.filter { $0.start.timeIntervalSince1970 <= Double(date) && Double(date) <= $0.end.timeIntervalSince1970 }
                #expect(try holds(SearchStretches.holds("?2", in: "?1"), periods, [date]) == !inside.isEmpty, "\(count) \(date)")
                for (start, end) in [(0, 2), (1, 20), (5, 5), (7, 8), (8, 9), (12, 13), (13, 16), (18, 20)] {
                    func meets(_ period: DateInterval) -> Bool { Double(start) <= period.end.timeIntervalSince1970 && Double(end) > period.start.timeIntervalSince1970 }
                    #expect(try holds(SearchStretches.meets("?2", "?3", in: "?1"), periods, [start, end]) == periods.contains(where: meets), "\(count) \(start)-\(end)")
                    #expect(
                        try holds(SearchStretches.holds("?2", in: "?1", with: ("?3", "?4")), periods, [date, start, end]) == inside.contains(where: meets),
                        "\(count) \(date) \(start)-\(end)"
                    )
                }
            }
        }
        #expect(try holds(SearchStretches.holds("?2", in: "?1"), nil, [5]))
        #expect(try holds(SearchStretches.meets("?2", "?3", in: "?1"), nil, [5, 6]))
        #expect(try !holds(SearchStretches.holds("NULL", in: "?1"), nil, []))
        try await library.close()
    }
}
