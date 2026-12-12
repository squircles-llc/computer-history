import Foundation

/// How the app writes a time: one rule for the time button, the search results and every time
/// in a moment's info. A time says its day only when the day is not the one the reader already
/// has in view, and then in the words the system's apps use for a day: "Today" and
/// "Yesterday", the weekday within the last week, the month and day before that, and the year
/// when it is not this year. Every day is counted from `now`: the present, as everywhere else on
/// the Mac, except for a text written ahead for the moment it will be read. Days are counted in
/// the formatter's calendar and its time zone.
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
    /// - Parameter toTheSecond: Whether the moment is named to the second: under a minute ago
    ///   as how long ago, and from then on by its day and time to the second ("Today at
    ///   8:18:03 AM"), as how long ago is said in one unit only.
    func string(for date: Date, toTheSecond: Bool = false) -> String {
        let elapsed = now.timeIntervalSince(date)
        if toTheSecond, elapsed >= 60 { return dayAndTime(date, toTheSecond: true, context: .unknown) }
        if elapsed < 3600 {
            // The system's words for a time ago, in whole seconds under a minute and in whole
            // minutes after, never less than a second.
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.unitsStyle = .full
            formatter.dateTimeStyle = .numeric
            return formatter.localizedString(fromTimeInterval: -max(elapsed < 60 ? elapsed.rounded(.down) : (elapsed / 60).rounded(.down) * 60, 1))
        }
        return dayAndTime(date, toTheSecond: false, context: .unknown)
    }

    /// A time of something recorded around a moment, to the second: the time alone on the
    /// moment's day, and with its day on any other ("Yesterday at 11:02:15 PM").
    func time(_ date: Date, beside moment: Date) -> String {
        time(date, beside: moment, context: .unknown)
    }

    /// `time(_:beside:)` inside a sentence, its day's word as the middle of a sentence writes
    /// it: "Since yesterday at 11:02:15 PM".
    func timeInSentence(_ date: Date, beside moment: Date) -> String {
        time(date, beside: moment, context: .middleOfSentence)
    }

    private func time(_ date: Date, beside moment: Date, context: FormatStyleCapitalizationContext) -> String {
        calendar.isDate(date, inSameDayAs: moment)
            ? date.formatted(style(context).hour().minute().second()) : dayAndTime(date, toTheSecond: true, context: context)
    }

    /// A time inside a sentence, to the minute: the time alone today ("2:14 PM"), and with its
    /// day on any other ("yesterday at 9:05 PM"), the day's word as the middle of a sentence
    /// writes it.
    func timeInSentence(_ date: Date) -> String {
        guard !calendar.isDate(date, inSameDayAs: now) else { return date.formatted(style(.middleOfSentence).hour().minute()) }
        return dayAndTime(date, toTheSecond: false, context: .middleOfSentence)
    }

    /// The moment in full, weekday, date and time to the second, as the info's header writes it.
    func fullString(for date: Date) -> String {
        date.formatted(style(.unknown).weekday(.abbreviated).month(.abbreviated).day().year().hour().minute().second())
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
        case 0, 1: return relative(date, time: .none, context: .unknown)
        case 2...6: return date.formatted(style(.unknown).weekday(.wide))
        default:
            let isThisYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            let day = style(.unknown).month(.abbreviated).day()
            return date.formatted(isThisYear ? day : day.year())
        }
    }

    /// A date of today or yesterday, as counted from `now`, in the locale's words for them and
    /// its way of joining them to a time. Only relative date formatting has those words, and it
    /// counts from the system's present; so the date is moved by the whole days between `now`
    /// and the present, keeping its time of day, and written from there. A text written now for
    /// a notification delivered tomorrow then says "yesterday" for today.
    private func relative(_ date: Date, time: DateFormatter.Style, context: FormatStyleCapitalizationContext) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.doesRelativeDateFormatting = true
        if context == .middleOfSentence { formatter.formattingContext = .middleOfSentence }
        formatter.dateStyle = .medium
        formatter.timeStyle = time
        let shift = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: Date())).day ?? 0
        return formatter.string(from: calendar.date(byAdding: .day, value: shift, to: date) ?? date)
    }

    /// The formatter's style, with how the text it is put in capitalizes its words: in the
    /// middle of a sentence a day's word is written as such a sentence writes it.
    private func style(_ context: FormatStyleCapitalizationContext) -> Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone, capitalizationContext: context)
    }

    /// A time with its day, in the forms Messages and Finder use: "Yesterday at 11:02 PM",
    /// "Monday 11:02 PM", "Dec 3 at 11:02 PM", "Dec 3, 2025 at 11:02 PM" in English, each
    /// worded and joined by the locale.
    private func dayAndTime(_ date: Date, toTheSecond: Bool, context: FormatStyleCapitalizationContext) -> String {
        let time = toTheSecond ? style(context).hour().minute().second() : style(context).hour().minute()
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? .max
        switch days {
        case 0, 1: return relative(date, time: toTheSecond ? .medium : .short, context: context)
        case 2...6: return date.formatted(time.weekday(.wide))
        default:
            let isThisYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            let day = time.month(.abbreviated).day()
            return date.formatted(isThisYear ? day : day.year())
        }
    }
}
