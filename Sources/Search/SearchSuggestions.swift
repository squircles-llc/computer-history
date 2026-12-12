import Foundation

/// The tokens offered while a query is typed: the days, apps, sites and people that the last
/// words typed begin to name.
///
/// Apps, sites and people are matched by prefix against what the library recorded: the words
/// typed at the end of the query begin the app's name or one of its words, the site's host or
/// a part of it after a dot, or the person's name or one of its words, or one of their
/// handles; case and accents do not count. Each kind keeps the order it is
/// given in, the one most recently in front first, as the system's own completions rank
/// recent items first. Days are read from the words typed by Foundation's data detector,
/// and "Today" and "Yesterday" are also offered as they are begun.
nonisolated struct SearchSuggestions: Sendable {
    /// A token offered, and how many characters at the end of the query it takes the place of.
    struct Suggestion: Sendable, Hashable {
        let token: SearchToken
        let replacedCount: Int
    }

    /// The apps recorded, the most recently in front first.
    var apps: [(bundleID: String, name: String)] = []
    /// The sites recorded, by host, the most recently in front first.
    var sites: [String] = []
    /// The people the user had interactions with, the most recent first.
    var people: [Person] = []
    /// How many of each kind are found at most.
    static let limit = 5
    /// How many are offered in all, so that the list stays short enough to leave the filters
    /// and the first results in view: shared among the kinds one at a time, in their order,
    /// so that each kind found has a place.
    static let total = 8
    /// How many words at the end of a query are read as the start of a name.
    private static let longestName = 4

    /// The suggestions for a query's words, by kind in the order of `SearchToken.Kind`, with no
    /// token that `excluded` holds.
    /// - Parameter formatter: Gives the present, the calendar and the words for a day.
    func suggestions(for text: String, excluding excluded: [SearchToken] = [], formatter: MomentFormatter) -> [(kind: SearchToken.Kind, suggestions: [Suggestion])] {
        let held = Set(excluded.map(\.key))
        let fragments = Self.fragments(of: text)
        var found: [SearchToken.Kind: [Suggestion]] = [:]
        func offer(_ suggestion: Suggestion) {
            guard !held.contains(suggestion.token.key), found[suggestion.token.kind, default: []].count < Self.limit,
                  found[suggestion.token.kind]?.contains(where: { $0.token.key == suggestion.token.key }) != true else { return }
            found[suggestion.token.kind, default: []].append(suggestion)
        }
        for period in Self.periods(in: text, formatter: formatter) { offer(period) }
        for app in apps {
            // The longest words typed that begin the name are what the token takes the place of.
            let name = Self.folded(app.name)
            let words = name.split(separator: " ").map(String.init)
            if let fragment = fragments.first(where: { fragment in name.hasPrefix(fragment.words) || words.contains { $0.hasPrefix(fragment.words) } }) {
                offer(Suggestion(token: .app(bundleID: app.bundleID, name: app.name), replacedCount: fragment.count))
            }
        }
        for host in sites {
            // A host is one word: only the last word typed can begin it.
            guard let fragment = fragments.last else { break }
            let labels = host.split(separator: ".")
            let ends = labels.indices.dropLast().map { labels[$0...].joined(separator: ".") }
            if ends.contains(where: { $0.hasPrefix(fragment.words) }) {
                offer(Suggestion(token: .site(host: host), replacedCount: fragment.count))
            }
        }
        for person in people {
            let name = Self.folded(person.name ?? "")
            let words = name.split(separator: " ").map(String.init)
            let handles = person.handles.map { Self.folded($0.handle.identifier) }
            if let fragment = fragments.first(where: { fragment in
                (!name.isEmpty && name.hasPrefix(fragment.words)) || words.contains { $0.hasPrefix(fragment.words) }
                    || handles.contains { $0.hasPrefix(fragment.words) }
            }) {
                offer(Suggestion(token: .person(person), replacedCount: fragment.count))
            }
        }
        // Each kind found takes one place in turn until the total is offered.
        var kept: [SearchToken.Kind: Int] = [:]
        var left = Self.total
        while left > 0 {
            let before = left
            for kind in SearchToken.Kind.allCases where left > 0 && kept[kind, default: 0] < found[kind]?.count ?? 0 {
                kept[kind, default: 0] += 1
                left -= 1
            }
            if left == before { break }
        }
        return SearchToken.Kind.allCases.compactMap { kind in
            guard let suggestions = found[kind], let count = kept[kind], count > 0 else { return nil }
            return (kind, Array(suggestions.prefix(count)))
        }
    }

    /// The ends of the query that can begin a name, the longest first: the last word, the
    /// last two, and so on, each folded with one space between words, and how many characters
    /// of the query it is. None when the query ends in a space, where nothing is begun.
    static func fragments(of text: String) -> [(words: String, count: Int)] {
        guard let last = text.last, !last.isWhitespace else { return [] }
        let words = text.split(whereSeparator: \.isWhitespace).suffix(longestName)
        return words.indices.map { start in
            (folded(words[start...].joined(separator: " ")), text.distance(from: words[start].startIndex, to: text.endIndex))
        }
    }

    /// The days that the end of the query names: a day or a range of days that the data
    /// detector reads in it, or the start of the words for today and yesterday.
    ///
    /// A day is in the past or today, since nothing is recorded later: the detector reads a
    /// weekday or a date without a year as the next one, so a weekday later than today is
    /// taken a week earlier and a date without a year later than today a year earlier. A day
    /// still later than today, such as tomorrow, is not offered.
    static func periods(in text: String, formatter: MomentFormatter) -> [Suggestion] {
        let calendar = formatter.calendar
        let today = calendar.startOfDay(for: formatter.now)
        var periods: [Suggestion] = []
        func days(from first: Date, through last: Date) -> DateInterval? {
            guard let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: last)) else { return nil }
            return DateInterval(start: calendar.startOfDay(for: first), end: end)
        }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
        let whole = NSRange(text.startIndex..., in: text)
        for match in detector?.matches(in: text, range: whole) ?? [] where NSMaxRange(match.range) == whole.length {
            guard var start = match.date, let words = Range(match.range, in: text).map({ String(text[$0]) }) else { continue }
            if calendar.startOfDay(for: start) > today {
                if Self.namesAWeekday(words, formatter: formatter) {
                    start = calendar.date(byAdding: .day, value: -7, to: start) ?? start
                } else if words.contains(where: \.isNumber), words.firstMatch(of: /\d{4}/) == nil {
                    start = calendar.date(byAdding: .year, value: -1, to: start) ?? start
                }
            }
            guard calendar.startOfDay(for: start) <= today else { continue }
            let last = min(start.addingTimeInterval(match.duration), formatter.now)
            if let period = days(from: start, through: last) {
                periods.append(Suggestion(token: .period(period), replacedCount: words.count))
            }
        }
        // The words for today and yesterday are read by the detector only once whole.
        if let fragment = fragments(of: text).last {
            for offset in [0, -1] {
                guard let day = calendar.date(byAdding: .day, value: offset, to: today), let period = days(from: day, through: day) else { continue }
                if folded(formatter.day(day)).hasPrefix(fragment.words) {
                    periods.append(Suggestion(token: .period(period), replacedCount: fragment.count))
                }
            }
        }
        return periods
    }

    /// Whether words hold the name of a weekday, whole or short, in the formatter's locale.
    private static func namesAWeekday(_ words: String, formatter: MomentFormatter) -> Bool {
        var calendar = formatter.calendar
        calendar.locale = formatter.locale
        let names = Set((calendar.weekdaySymbols + calendar.shortWeekdaySymbols).map(folded))
        return words.split(whereSeparator: { !$0.isLetter }).contains { names.contains(folded(String($0))) }
    }

    /// A string as names are compared: without case or accents, by the rules of the user's
    /// language (in Turkish, “I” folds to “ı”, not “i”).
    static func folded(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
}
