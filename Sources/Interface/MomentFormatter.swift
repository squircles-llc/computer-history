import Foundation

/// How the app writes a time: one rule for the time button, the search results and every time
/// in a moment's info. A time says its day only when the day is not the one the reader already
/// has in view, and then in the words the system's apps use for a day: "Today" and
/// "Yesterday", the weekday within the last week, the month and day before that, and the year
/// when it is not this year. "Today" and "Yesterday" count from the present, as everywhere else
/// on the Mac. Days are counted in the formatter's calendar and its time zone.
nonisolated struct MomentFormatter: Sendable {
    /// The present, which "ago", "Today" and "Yesterday" count from.
    var now: Date
    var calendar: Calendar
    var locale: Locale

    init(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) {
        self.now = now
        self.calendar = calendar
        self.locale = locale
    }

    /// The moment shown, as the time button and a search result write it: "26 seconds ago",
    /// "3 minutes ago", then its day and time to the minute.
    func string(for date: Date) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 {
            let seconds = max(Int(elapsed), 1)
            return seconds == 1 ? "1 second ago" : "\(seconds) seconds ago"
        }
        if elapsed < 3600 {
            let minutes = Int(elapsed / 60)
            return minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago"
        }
        return dayAndTime(date, toTheSecond: false)
    }

    /// A time of something recorded around a moment, to the second: the time alone on the
    /// moment's day, and with its day on any other.
    func time(_ date: Date, beside moment: Date) -> String {
        calendar.isDate(date, inSameDayAs: moment) ? date.formatted(style.hour().minute().second()) : dayAndTime(date, toTheSecond: true)
    }

    /// The moment in full, weekday, date and time to the second, as the info's header writes it.
    func fullString(for date: Date) -> String {
        date.formatted(style.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute().second())
    }

    /// Whole days, from the start of the first to the start of the day after the last: one day
    /// in the words a time's day is written in ("Today", "Yesterday", "Monday", "Dec 3",
    /// "Dec 3, 2025"), several as the locale writes a range of dates ("Dec 3 – 5").
    func days(_ period: DateInterval) -> String {
        let first = calendar.startOfDay(for: period.start)
        let last = calendar.startOfDay(for: period.end.addingTimeInterval(-1))
        guard last > first else { return day(first) }
        let isThisYear = calendar.isDate(first, equalTo: now, toGranularity: .year) && calendar.isDate(last, equalTo: now, toGranularity: .year)
        var interval = Date.IntervalFormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day()
        if !isThisYear { interval = interval.year() }
        return (first..<last).formatted(interval)
    }

    /// A day alone, in the words `dayAndTime` gives a day.
    func day(_ date: Date) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? .max
        switch days {
        case 0, 1:
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.doesRelativeDateFormatting = true
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter.string(from: date)
        case 2...6: return date.formatted(style.weekday(.wide))
        default:
            let isThisYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            let day = style.month(.abbreviated).day()
            return date.formatted(isThisYear ? day : day.year())
        }
    }

    private var style: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    /// A time with its day, in the forms Messages and Finder use: "Yesterday at 11:02 PM",
    /// "Monday 11:02 PM", "Dec 3 at 11:02 PM", "Dec 3, 2025 at 11:02 PM" in English, each
    /// worded and joined by the locale.
    private func dayAndTime(_ date: Date, toTheSecond: Bool) -> String {
        let time = toTheSecond ? style.hour().minute().second() : style.hour().minute()
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? .max
        switch days {
        case 0, 1:
            // Only relative date formatting has the locale's words for today and yesterday and
            // its way of joining them to a time. It counts from the system's present, which is
            // `now` wherever the app writes a time.
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.doesRelativeDateFormatting = true
            formatter.dateStyle = .medium
            formatter.timeStyle = toTheSecond ? .medium : .short
            return formatter.string(from: date)
        case 2...6: return date.formatted(time.weekday(.wide))
        default:
            let isThisYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            let day = time.month(.abbreviated).day()
            return date.formatted(isThisYear ? day : day.year())
        }
    }
}
