import Foundation

/// Describes a moment in time the way the timeline shows it.
enum MomentFormatter {
    /// "26 seconds ago", "3 minutes ago", then a clock time, then a date.
    static func string(for date: Date, relativeTo now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 {
            let seconds = max(Int(elapsed), 1)
            return seconds == 1 ? "1 second ago" : "\(seconds) seconds ago"
        }
        if elapsed < 3600 {
            let minutes = Int(elapsed / 60)
            return minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago"
        }
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today, " + date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday, " + date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year().hour().minute())
    }
}
