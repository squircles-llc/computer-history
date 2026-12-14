import Foundation
import Testing
@testable import App

/// What the search field offers while a query is typed, and the query its tokens make.
struct SearchSuggestionsTests {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// The data detector and the words for today count from the system's present, so the
    /// formatter's present is the system's.
    private static func formatter() -> MomentFormatter {
        MomentFormatter(now: Date(), calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    private static func day(_ offset: Int) -> DateInterval {
        let start = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: Date()))!
        return DateInterval(start: start, end: calendar.date(byAdding: .day, value: 1, to: start)!)
    }

    private static let catalog = SearchSuggestions(
        apps: [
            (bundleID: "com.example.safe", name: "Safe Box"), (bundleID: "com.apple.Safari", name: "Safari"),
            (bundleID: "com.example.cut", name: "Final Cut Pro"), (bundleID: "com.example.notes", name: "Notes"),
        ],
        sites: ["www.github.com", "gist.github.com", "news.example.org"],
        people: [
            person(PersonHandle(identifier: "+15550001", app: nil), name: "Ana Lima"),
            person(PersonHandle(identifier: "safe@example.com", app: nil), name: nil),
        ]
    )

    private static func person(_ handle: PersonHandle, name: String?) -> Person {
        Person(handles: [PersonHandleRecord(handle: handle, name: name, lastDate: Date(), bundleID: nil, contacts: [])], card: nil)
    }

    private func suggestions(_ text: String, excluding: [SearchToken] = []) -> [SearchToken.Kind: [SearchSuggestions.Suggestion]] {
        Dictionary(uniqueKeysWithValues: Self.catalog.suggestions(for: text, excluding: excluding, formatter: Self.formatter()).map { ($0.kind, $0.suggestions) })
    }

    @Test func appsAreSuggestedByTheStartOfTheirNameOrOfAWordInIt() {
        let found = suggestions("invoice saf")
        // In the order given: the app most recently in front first.
        #expect(found[.app]?.map(\.token) == [.app(bundleID: "com.example.safe", name: "Safe Box"), .app(bundleID: "com.apple.Safari", name: "Safari")])
        #expect(found[.app]?.map(\.replacedCount) == [3, 3])
        // A word inside the name; case and accents do not count.
        #expect(suggestions("CÚT")[.app]?.map(\.token) == [.app(bundleID: "com.example.cut", name: "Final Cut Pro")])
        // Several words typed begin a name of several words, and the token takes all of them.
        let cut = suggestions("plan  final cu")[.app]
        #expect(cut?.map(\.token) == [.app(bundleID: "com.example.cut", name: "Final Cut Pro")])
        #expect(cut?.map(\.replacedCount) == [8])
        // Nothing is begun after a space, and a token already in the field is not offered again.
        #expect(suggestions("saf ").isEmpty)
        #expect(suggestions("saf", excluding: [.app(bundleID: "com.apple.Safari", name: "Safari")])[.app]?.map(\.token) == [.app(bundleID: "com.example.safe", name: "Safe Box")])
    }

    @Test func sitesAreSuggestedByTheStartOfTheirHostOrOfAPartAfterADot() {
        #expect(suggestions("git")[.site]?.map(\.token) == [.site(host: "www.github.com"), .site(host: "gist.github.com")])
        #expect(suggestions("gis")[.site]?.map(\.token) == [.site(host: "gist.github.com")])
        #expect(suggestions("example.o")[.site]?.map(\.token) == [.site(host: "news.example.org")])
        // The last part alone, the domain's ending, names no site.
        #expect(suggestions("org")[.site] == nil)
        #expect(SearchToken.site(host: "www.github.com").title(formatter: Self.formatter(), appName: { $0 }) == "github.com")
    }

    @Test func daysAreReadFromTheWordsTypedAndAreNeverLaterThanToday() throws {
        #expect(suggestions("budget yesterday")[.period]?.map(\.token) == [.period(Self.day(-1))])
        #expect(suggestions("budget yesterday")[.period]?.first?.replacedCount == 9)
        // The words for today and yesterday are offered as they are begun.
        #expect(suggestions("yest")[.period]?.map(\.token) == [.period(Self.day(-1))])
        #expect(suggestions("to")[.period]?.map(\.token) == [.period(Self.day(0))])
        // A weekday is the last one, today's included.
        let weekday = Self.calendar.date(byAdding: .day, value: -3, to: Date())!
        let name = weekday.formatted(Date.FormatStyle(locale: Locale(identifier: "en_US")).weekday(.wide))
        #expect(suggestions(name)[.period]?.map(\.token) == [.period(Self.day(-3))])
        // A date without a year that is still to come this year is last year's.
        let ahead = Self.calendar.date(byAdding: .day, value: 40, to: Date())!
        let written = ahead.formatted(Date.FormatStyle(locale: Locale(identifier: "en_US")).month(.abbreviated).day())
        let found = try #require(suggestions(written)[.period]?.first?.token)
        guard case .period(let period) = found else { Issue.record("Not a period: \(found)"); return }
        #expect(period.start < Date())
        #expect(Self.calendar.component(.day, from: period.start) == Self.calendar.component(.day, from: ahead))
        // Tomorrow is nothing recorded.
        #expect(suggestions("tomorrow")[.period] == nil)
        // A range of days is one period, from the start of the first to the end of the last.
        let range = try #require(suggestions("Dec 1 to Dec 3, 2025")[.period]?.first?.token)
        guard case .period(let days) = range else { Issue.record("Not a period: \(range)"); return }
        #expect(Self.calendar.dateComponents([.year, .month, .day], from: days.start) == DateComponents(year: 2025, month: 12, day: 1))
        #expect(days.duration == 3 * 86_400)
    }

    @Test func peopleAreSuggestedByTheirNameOrHandleAfterTheOtherKinds() {
        let found = Self.catalog.suggestions(for: "lim", formatter: Self.formatter())
        #expect(found.map(\.kind) == [.person])
        // Without a card, the token says which handle it stands for.
        #expect(found.first?.suggestions.map { $0.token.title(formatter: Self.formatter(), appName: { $0 }) } == ["Ana Lima · +1 (555) 000-1"])
        // A person without a name is known by their handle; the kinds keep their order.
        #expect(Self.catalog.suggestions(for: "saf", formatter: Self.formatter()).map(\.kind) == [.app, .person])
        #expect(suggestions("+1555")[.person]?.count == 1)
        #expect(SearchPanelView.title(of: .person) == "People")
        // A person token keeps the search to all of their handles.
        let card = ContactCard(identifier: "A", name: "A", picture: nil)
        let records = [PersonHandle(identifier: "+1", app: nil), PersonHandle(identifier: "a@b.c", app: nil)].map {
            PersonHandleRecord(handle: $0, name: nil, lastDate: Date(), bundleID: nil, contacts: [])
        }
        let person = Person(handles: records, card: card)
        #expect(SearchToken.query(text: "", tokens: [.person(person)], isLimitedToMarked: false).handles == Set(person.personHandles))
    }

    /// At most eight are offered in all, so that the list leaves the filters in view, shared
    /// among the kinds one at a time: each kind found keeps a place.
    @Test func atMostEightAreOfferedSharedAmongTheKinds() {
        let catalog = SearchSuggestions(
            apps: (1...6).map { (bundleID: "com.example.a\($0)", name: "Alpha \($0)") },
            sites: (1...6).map { "alpha\($0).example.com" },
            people: (1...6).map { Self.person(PersonHandle(identifier: "alpha\($0)@example.com", app: nil), name: "Alpha Person \($0)") }
        )
        let found = Dictionary(uniqueKeysWithValues: catalog.suggestions(for: "alpha", formatter: Self.formatter()).map { ($0.kind, $0.suggestions) })
        #expect(found.values.map(\.count).reduce(0, +) == 8)
        #expect(found[.app]?.count == 3 && found[.site]?.count == 3 && found[.person]?.count == 2)
        // A kind with fewer leaves its places to the others.
        let few = SearchSuggestions(apps: catalog.apps, sites: [], people: Array(catalog.people.prefix(1)))
        let counts = few.suggestions(for: "alpha", formatter: Self.formatter()).map(\.suggestions.count)
        #expect(counts == [5, 1])
    }

    @Test func tokensMakeTheQueryAndThereIsOnePeriod() {
        let tokens = [
            SearchToken.app(bundleID: "com.apple.Safari", name: "Safari"), .site(host: "www.github.com"), .period(Self.day(-1)),
        ]
        let query = SearchToken.query(text: "pull request", tokens: tokens, isLimitedToMarked: true)
        // The day's period holds its last moment and not the midnight that starts the next day.
        let day = Self.day(-1)
        let searched = DateInterval(start: day.start, end: Library.lastMoment(before: day.end))
        #expect(query == SearchQuery(text: "pull request", bundleIDs: ["com.apple.Safari"], hosts: ["www.github.com"], isLimitedToMarked: true, period: searched))
        #expect(searched.end < day.end && !searched.contains(Self.day(0).start) && searched.contains(day.end.addingTimeInterval(-0.001)))
        // A second period takes the place of the first; a token already there is not added again.
        let replaced = SearchToken.adding(.period(Self.day(0)), to: tokens)
        #expect(replaced.map(\.key) == [tokens[0].key, tokens[1].key, SearchToken.period(Self.day(0)).key])
        #expect(SearchToken.adding(tokens[0], to: tokens) == tokens)
    }
}
