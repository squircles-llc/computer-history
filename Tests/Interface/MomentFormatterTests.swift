import Foundation
import Testing
@testable import App

/// Every time the app writes says its day when the day is not the one in view, in the words
/// the system's apps use, counted in the formatter's calendar and time zone.
struct MomentFormatterTests {
    private static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private static let utc = calendar("UTC")

    /// A time in UTC.
    private static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private static func formatter(now: Date, calendar: Calendar = utc) -> MomentFormatter {
        MomentFormatter(now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    /// The text with the narrow space that recent locales put before AM and PM as a space.
    private static func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }

    @Test func aTimeOnTheMomentsDayIsTheTimeAlone() {
        let moment = Self.date(2026, 12, 9, 8, 30, 0)
        let formatter = Self.formatter(now: Self.date(2026, 12, 11, 12, 0, 0))
        #expect(Self.plain(formatter.time(Self.date(2026, 12, 9, 8, 18, 3), beside: moment)) == "8:18:03 AM")
        #expect(Self.plain(formatter.time(Self.date(2026, 12, 9, 0, 0, 0), beside: moment)) == "12:00:00 AM")
    }

    /// "Today" and "Yesterday" count from the present, not from the moment shown.
    @Test func todayAndYesterdayCountFromThePresent() {
        let now = Self.date(2026, 12, 13, 12, 0, 0)
        let formatter = Self.formatter(now: now)
        let today = Self.utc.startOfDay(for: now)
        // The moment is today; a state began yesterday.
        let lastNight = today.addingTimeInterval(-3467)
        #expect(Self.plain(formatter.time(lastNight, beside: today.addingTimeInterval(10))) == "Yesterday at 11:02:13 PM")
        // The moment is yesterday; something after it happened today.
        #expect(Self.plain(formatter.time(today.addingTimeInterval(5), beside: today.addingTimeInterval(-10))) == "Today at 12:00:05 AM")
        #expect(Self.plain(formatter.string(for: lastNight)) == "Yesterday at 11:02 PM")
    }

    /// Crossing midnight does not change how the time button names the last hour.
    @Test func theLastHourCanBeginYesterday() {
        let lastNight = Self.date(2026, 12, 12, 23, 2, 13)
        let within = Self.formatter(now: lastNight.addingTimeInterval(3599))
        let boundary = Self.formatter(now: lastNight.addingTimeInterval(3600))
        #expect(within.string(for: lastNight) == "59 minutes ago")
        #expect(Self.plain(boundary.string(for: lastNight)) == "Yesterday at 11:02 PM")
    }

    /// Across midnight, a moment of an earlier week: the weekday within the last week, the
    /// month and day before that.
    /// To the second, the time button says how long ago under a minute, and the day and the
    /// time to the second from then on, where "ago" would round to the minute.
    @Test func theMomentToTheSecond() {
        let now = Self.date(2026, 12, 9, 12, 0, 0)
        let formatter = Self.formatter(now: now)
        #expect(Self.plain(formatter.string(for: now.addingTimeInterval(-26), toTheSecond: true)) == Self.plain(formatter.string(for: now.addingTimeInterval(-26))))
        #expect(Self.plain(formatter.string(for: Self.date(2026, 12, 6, 8, 18, 3), toTheSecond: true)) == "Sunday 8:18:03 AM")
        #expect(Self.plain(formatter.string(for: Self.date(2026, 12, 6, 8, 18, 3))) == "Sunday 8:18 AM")
    }

    @Test func acrossMidnight() {
        let moment = Self.date(2026, 12, 7, 0, 0, 10)
        let before = Self.date(2026, 12, 6, 23, 59, 55)
        #expect(Self.plain(Self.formatter(now: Self.date(2026, 12, 11, 12, 0, 0)).time(before, beside: moment)) == "Sunday 11:59:55 PM")
        #expect(Self.plain(Self.formatter(now: Self.date(2026, 12, 20, 12, 0, 0)).time(before, beside: moment)) == "Dec 6 at 11:59:55 PM")
        // The moment's own time stays the time alone.
        #expect(Self.plain(Self.formatter(now: Self.date(2026, 12, 20, 12, 0, 0)).time(moment, beside: moment)) == "12:00:10 AM")
    }

    /// The year is written when it is not this year's.
    @Test func acrossAYear() {
        let moment = Self.date(2027, 1, 1, 0, 0, 5)
        let before = Self.date(2026, 12, 31, 23, 59, 50)
        #expect(Self.plain(Self.formatter(now: Self.date(2027, 1, 2, 9, 0, 0)).time(before, beside: moment)) == "Thursday 11:59:50 PM")
        #expect(Self.plain(Self.formatter(now: Self.date(2027, 3, 1, 9, 0, 0)).time(before, beside: moment)) == "Dec 31, 2026 at 11:59:50 PM")
    }

    /// Days are the days of the time zone the times are written in: the same two instants are
    /// on one day in UTC and on two in Tokyo, nine hours ahead.
    @Test func daysFollowTheTimeZone() {
        let moment = Self.date(2026, 12, 9, 16, 0, 0)
        let before = Self.date(2026, 12, 9, 14, 30, 0)
        let now = Self.date(2026, 12, 20, 12, 0, 0)
        #expect(Self.plain(Self.formatter(now: now).time(before, beside: moment)) == "2:30:00 PM")
        let tokyo = Self.formatter(now: now, calendar: Self.calendar("Asia/Tokyo"))
        #expect(Self.plain(tokyo.time(before, beside: moment)) == "Dec 9 at 11:30:00 PM")
        #expect(Self.plain(tokyo.time(moment, beside: moment)) == "1:00:00 AM")
    }

    /// Days alone, as a period token writes them: a day in the words of a time's day, several
    /// as the locale writes a range of dates.
    @Test func daysAloneAndRangesOfDays() {
        let now = Self.date(2026, 12, 13, 12, 0, 0)
        let formatter = Self.formatter(now: now)
        let today = Self.utc.startOfDay(for: now)
        let day: TimeInterval = 86_400
        #expect(formatter.days(DateInterval(start: today, duration: day)) == "Today")
        #expect(formatter.days(DateInterval(start: today.addingTimeInterval(-day), duration: day)) == "Yesterday")
        let later = Self.formatter(now: Self.date(2026, 12, 20, 12, 0, 0))
        #expect(later.days(DateInterval(start: Self.date(2026, 12, 17, 0, 0, 0), duration: day)) == "Thursday")
        #expect(later.days(DateInterval(start: Self.date(2026, 12, 3, 0, 0, 0), duration: day)) == "Dec 3")
        #expect(later.days(DateInterval(start: Self.date(2025, 12, 3, 0, 0, 0), duration: day)) == "Dec 3, 2025")
        #expect(Self.plain(later.days(DateInterval(start: Self.date(2026, 12, 3, 0, 0, 0), duration: 3 * day))).replacingOccurrences(of: "\u{2009}", with: " ") == "Dec 3 – 5")
    }

    /// The moment shown, as the time button and search results write it.
    @Test func theMomentShown() {
        let now = Self.date(2026, 12, 11, 12, 0, 0)
        let formatter = Self.formatter(now: now)
        #expect(formatter.string(for: now.addingTimeInterval(-26)) == "26 seconds ago")
        #expect(formatter.string(for: now.addingTimeInterval(-60)) == "1 minute ago")
        #expect(Self.plain(formatter.string(for: Self.date(2026, 12, 7, 8, 18, 3))) == "Monday 8:18 AM")
        #expect(Self.plain(formatter.string(for: Self.date(2026, 11, 3, 8, 18, 3))) == "Nov 3 at 8:18 AM")
        #expect(Self.plain(formatter.string(for: Self.date(2025, 11, 3, 8, 18, 3))) == "Nov 3, 2025 at 8:18 AM")
        #expect(Self.plain(formatter.fullString(for: Self.date(2026, 12, 9, 8, 18, 3))) == "Wed, Dec 9, 2026 at 8:18:03 AM")
    }
}
