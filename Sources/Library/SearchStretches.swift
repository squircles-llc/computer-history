import Foundation
import SQLite3

/// The stretches of time that a search is kept to, in order and apart, as the library's
/// statements are given them: each one's start and end as dates are stored, packed. A
/// statement asks of a row whether its time is in one of them, and a binary search answers,
/// so that a person talked to a thousand times costs a row little more than one stretch.
nonisolated enum SearchStretches {
    /// - Parameter periods: `nil` is one stretch of all time.
    static func packed(_ periods: [DateInterval]?) -> Data {
        let periods = periods ?? [DateInterval(start: .distantPast, end: .distantFuture)]
        return periods.flatMap { [$0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970] }.withUnsafeBytes { Data($0) }
    }

    /// The SQL that holds when the date `date` falls in one of the stretches bound at `parameter`, its start and
    /// end included; with `start` and `end`, only when the time between them meets that stretch too.
    static func holds(_ date: String, in parameter: String, with span: (start: String, end: String)? = nil) -> String {
        "isInStretch(\(parameter), \(date)\(span.map { ", \($0.start), \($0.end)" } ?? ""))"
    }

    /// The SQL that holds when the time from `start` to `end` meets one of the stretches bound at `parameter`.
    static func meets(_ start: String, _ end: String, in parameter: String) -> String {
        "meetsStretch(\(parameter), \(start), \(end))"
    }

    static func defineFunctions(in database: SQLiteDatabase) throws {
        for argumentCount: Int32 in [2, 4] {
            try database.define(function: "isInStretch", argumentCount: argumentCount) { call in
                let date = call.double(1)
                let stretch = call.withBytes(0) { last(in: $0) { $0 <= date } }
                guard !call.isNull(1), let stretch, date <= stretch.end else { return call.answer(0) }
                call.answer(argumentCount == 2 || meets(stretch, from: call.double(2), to: call.double(3)) ? 1 : 0)
            }
        }
        try database.define(function: "meetsStretch", argumentCount: 3) { call in
            let (start, end) = (call.double(1), call.double(2))
            // The last one that begins before the end is the only one that can reach the start.
            let stretch = call.withBytes(0) { last(in: $0) { $0 < end } }
            call.answer(stretch.map { meets($0, from: start, to: end) } == true ? 1 : 0)
        }
    }

    private static func meets(_ stretch: (start: Double, end: Double), from start: Double, to end: Double) -> Bool {
        start <= stretch.end && end > stretch.start
    }

    /// The last stretch whose start `isBefore` holds for, which it does for the first ones.
    private static func last(in bytes: UnsafeRawBufferPointer, where isBefore: (Double) -> Bool) -> (start: Double, end: Double)? {
        func number(_ index: Int) -> Double { bytes.loadUnaligned(fromByteOffset: index * 8, as: Double.self) }
        var low = 0, high = bytes.count / 16
        while low < high {
            let middle = (low + high) / 2
            if isBefore(number(middle * 2)) { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : (number(low * 2 - 2), number(low * 2 - 1))
    }
}
