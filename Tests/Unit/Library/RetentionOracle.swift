import Foundation
import Testing
@testable import App

/// What a library must hold and answer after everything before a boundary was deleted,
/// worked out from the inputs of a test alone. Nothing here calls the library. The boundary
/// is the start of the earliest movie or sound that holds the date of the deletion, or that
/// date when none does.
///
/// A point is a record with one date: it is kept when its date is the boundary or later. A
/// stretch is something the recorder observed without a break: its part from the boundary on
/// is kept. A text made of pieces with their own times (typing, a sentence) keeps the pieces
/// from the boundary on.
struct RetentionModel {
    /// The boundary everything before which is deleted.
    let date: Date

    struct Point: Equatable {
        var name: String
        var date: Date
    }

    struct Stretch: Equatable {
        var name: String
        var start: Date
        /// `nil` while it still holds.
        var end: Date?
    }

    /// A text whose pieces each have a time.
    struct TimedText: Equatable {
        var name: String
        var pieces: [(date: Date, text: String)]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.name == rhs.name && lhs.pieces.map(\.date) == rhs.pieces.map(\.date) && lhs.pieces.map(\.text) == rhs.pieces.map(\.text)
        }
    }

    func keeps(_ point: Point) -> Bool { point.date >= date }

    func keeps(_ date: Date) -> Bool { date >= self.date }

    /// The part of a stretch that is kept, or `nil` when none is.
    func kept(_ stretch: Stretch) -> Stretch? {
        if let end = stretch.end, end <= date { return nil }
        return Stretch(name: stretch.name, start: max(stretch.start, date), end: stretch.end)
    }

    /// The pieces of a text that are kept, and those that are deleted.
    func split(_ text: TimedText) -> (kept: [String], deleted: [String]) {
        (text.pieces.filter { $0.date >= date }.map(\.text), text.pieces.filter { $0.date < date }.map(\.text))
    }

    /// The earliest time anything kept can have.
    func earliest(points: [Point], stretches: [Stretch]) -> Date? {
        (points.filter(keeps).map(\.date) + stretches.compactMap(kept).map(\.start)).min()
    }
}

/// The checks of the oracle. A check that the retention of today is known to fail is listed
/// in `RetentionKnownFaults` with what the user loses or can still reach; it then counts as
/// a known issue, and as a failure again on the day it starts to hold, so that the list
/// stays true.
enum RetentionOracle {
    /// Whether every condition holds, each worked out before the call.
    static func all(_ conditions: Bool...) -> Bool { conditions.allSatisfy(\.self) }

    static func check(
        _ name: String, _ holds: Bool, _ detail: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation
    ) {
        if let fault = RetentionKnownFaults.all[name] {
            withKnownIssue("\(name): \(fault.statement)", sourceLocation: sourceLocation) {
                #expect(holds, "\(name) \(detail())", sourceLocation: sourceLocation)
            }
        } else {
            #expect(holds, "\(name) \(detail())", sourceLocation: sourceLocation)
        }
    }
}

/// A fault of the retention that the oracle found.
struct RetentionFault {
    enum Occasion: String {
        case everyDay = "every day"
        case travelOrClock = "only with travel or a clock change"
        case afterCrash = "only after a crash"
        case oldData = "only old data"
    }

    /// What the user loses or can still reach.
    let statement: String
    let occasion: Occasion

    init(_ statement: String, _ occasion: Occasion) {
        self.statement = statement
        self.occasion = occasion
    }
}
