import AppKit
import Testing
@testable import App

/// The alert that asks for the period whose recordings are deleted.
@MainActor @Suite struct PeriodDeletionAlertTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()

    private static func date(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: hour, minute: minute, second: second))!
    }

    /// The period is first the minutes about the moment shown, whole, and never later than now.
    @Test func thePeriodStartsAroundTheMomentShown() {
        let past = PeriodDeletionAlert(around: Self.date(10, 30, 20), now: Self.date(15, 0), calendar: Self.calendar)
        #expect(past.period == DateInterval(start: Self.date(10, 25), end: Self.date(10, 36)))
        let recent = PeriodDeletionAlert(around: Self.date(14, 58), now: Self.date(15, 0, 10), calendar: Self.calendar)
        #expect(recent.period == DateInterval(start: Self.date(14, 53), end: Self.date(15, 1)))
        let present = PeriodDeletionAlert(around: nil, now: Self.date(15, 0, 10), calendar: Self.calendar)
        #expect(present.period == DateInterval(start: Self.date(14, 50), end: Self.date(15, 1)))
        #expect(present.end.maxDate == Self.date(15, 1) && present.start.maxDate == Self.date(15, 1))
    }

    /// A period that ends before it starts cannot be deleted.
    @Test func aPeriodTheWrongWayRoundCannotBeDeleted() throws {
        let question = PeriodDeletionAlert(around: Self.date(10, 30), now: Self.date(15, 0), calendar: Self.calendar)
        let delete = try #require(question.alert.buttons.first)
        #expect(delete.isEnabled && delete.hasDestructiveAction)
        question.start.dateValue = Self.date(11, 0)
        question.start.sendAction(question.start.action, to: question.start.target)
        #expect(!delete.isEnabled && question.period == nil)
        question.end.dateValue = Self.date(11, 1)
        question.end.sendAction(question.end.action, to: question.end.target)
        #expect(delete.isEnabled && question.period == DateInterval(start: Self.date(11, 0), end: Self.date(11, 1)))
        // The minute of now has only just begun: nothing of it can be deleted yet.
        #expect(PeriodDeletionAlert(around: nil, now: Self.date(15, 0), calendar: Self.calendar).period != nil)
        let present = PeriodDeletionAlert(around: nil, now: Self.date(15, 0).addingTimeInterval(0.5), calendar: Self.calendar)
        present.start.dateValue = Self.date(15, 0)
        present.start.sendAction(present.start.action, to: present.start.target)
        #expect(present.period == nil && present.alert.buttons.first?.isEnabled == false)
    }
}
