import Foundation

/// A thing a search is kept to, shown in the search field as a token: an app, a site, a
/// period of whole days or a person. The tokens of the field are the one place where these are set;
/// the Apps popover adds and removes app tokens.
nonisolated enum SearchToken: Sendable, Hashable {
    /// An app, by its bundle identifier, with the name it was recorded under.
    case app(bundleID: String, name: String)
    /// A site, by its host as sites are kept (`SiteRecord.host(of:)`).
    case site(host: String)
    /// Whole days, from the start of the first to the start of the day after the last, in
    /// the Mac's calendar.
    case period(DateInterval)
    /// Someone the user had interactions with (`PeopleDirectory`).
    case person(Person)

    enum Kind: Int, Sendable, CaseIterable, Comparable {
        // The order in which suggestions list the kinds.
        case period, app, site, person

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    var kind: Kind {
        switch self {
        case .app: .app
        case .site: .site
        case .period: .period
        case .person: .person
        }
    }

    /// What tells one token from another in the field: two tokens with one key are the same.
    var key: String {
        switch self {
        case .app(let bundleID, _): "app:\(bundleID)"
        case .site(let host): "site:\(host)"
        case .period(let period): "period:\(period.start.timeIntervalSinceReferenceDate):\(period.end.timeIntervalSinceReferenceDate)"
        case .person(let person): "person:\(person.key)"
        }
    }

    /// The token's words: the app's name, the site's host without the "www." most sites put
    /// before their name, the days as the app writes a day, or the person's name, with what
    /// tells their handle apart when no card of the user's contacts holds it
    /// (`Person.tokenTitle(appName:)`).
    /// - Parameter appName: The name of an app by its bundle identifier.
    func title(formatter: MomentFormatter, appName: (String) -> String) -> String {
        switch self {
        case .app(_, let name): name
        case .site(let host): SiteRecord.name(of: host)
        case .period(let period): formatter.days(period)
        case .person(let person): person.tokenTitle(appName: appName)
        }
    }

    /// The query of the words typed, with the tokens and the Marked filter. The field holds
    /// one period at most: a new period takes the place of the one before (`adding(_:to:)`).
    static func query(text: String, tokens: [SearchToken], isLimitedToMarked: Bool) -> SearchQuery {
        var query = SearchQuery(text: text, isLimitedToMarked: isLimitedToMarked)
        for token in tokens {
            switch token {
            case .app(let bundleID, _): query.bundleIDs.insert(bundleID)
            case .site(let host): query.hosts.insert(host)
            case .period(let period):
                // A token's days end at the midnight after the last of them, and a query's period
                // holds both of its ends: the moment at that midnight belongs to the next day.
                query.period = DateInterval(start: period.start, end: max(period.start, Library.lastMoment(before: period.end)))
            case .person(let person): query.people.append(SearchPerson(handles: Set(person.personHandles), name: person.card?.name))
            }
        }
        return query
    }

    /// The tokens with `token` added at the end, in place of a period when it is a period, and
    /// unchanged when they hold it already.
    static func adding(_ token: SearchToken, to tokens: [SearchToken]) -> [SearchToken] {
        guard !tokens.contains(where: { $0.key == token.key }) else { return tokens }
        return tokens.filter { token.kind != .period || $0.kind != .period } + [token]
    }
}
