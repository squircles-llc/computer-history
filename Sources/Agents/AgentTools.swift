import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

/// The apps the user excluded from recording, as they are now. What the library still holds
/// of them, from before they were excluded, is not given to agents.
nonisolated final class AgentExclusions: Sendable {
    private struct State {
        var bundleIDs: Set<String> = []
        var revision = 0
    }

    private let state = Mutex(State())

    func set(_ bundleIDs: Set<String>) {
        state.withLock {
            guard $0.bundleIDs != bundleIDs else { return }
            $0.bundleIDs = bundleIDs
            $0.revision += 1
        }
    }

    var current: Set<String> { state.withLock { $0.bundleIDs } }

    /// Comparing the sets alone would miss an exclusion added and removed during a read.
    var revision: Int { state.withLock { $0.revision } }

    /// Only the immediate, nonblocking transfer belongs inside this check. Encoding
    /// and waiting for a slow reader must leave the list free to change.
    func ifCurrent<T: Sendable>(_ revision: Int, _ transfer: () -> T) -> T? {
        state.withLock { $0.revision == revision ? transfer() : nil }
    }
}

/// The tools an agent may call: each reads the library and none writes to it.
///
/// Every answer is JSON in a text block, with times in ISO 8601 in this Mac's time zone and
/// a link (`LibraryLink`) for each moment, span, passage and app it names, so that an
/// agent can keep it and come back to it with `moment`. Whatever shows or names an app the
/// user excluded is left out, wherever it was recorded.
nonisolated struct AgentTools: Sendable {
    let library: Library
    let people: PeopleDirectory
    let semanticIndex: SemanticIndex?
    let pictureSearch: PictureSearch?
    let reranker: Reranker?
    let imageProvider: FrameImageProvider
    let exclusions: AgentExclusions
    let scheme: String

    init(
        library: Library, people: PeopleDirectory, semanticIndex: SemanticIndex?, pictureSearch: PictureSearch?, reranker: Reranker?,
        imageProvider: FrameImageProvider, exclusions: AgentExclusions, scheme: String = LibraryLink.scheme
    ) {
        self.library = library
        self.people = people
        self.semanticIndex = semanticIndex
        self.pictureSearch = pictureSearch
        self.reranker = reranker
        self.imageProvider = imageProvider
        self.exclusions = exclusions
        self.scheme = scheme
    }

    /// The most characters of one text an answer holds; the rest is cut and the cut is said.
    static let textBudget = 20_000
    /// The most characters of a passage in a list of search results.
    static let excerptLength = 400

    /// A tool call that cannot be done as asked, with what to change.
    struct Refusal: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    // MARK: Definitions

    private static let linkOrTime: JSONValue = [
        "type": "string",
        "description": "A link from another answer (moment, span, passage, app, site, page or file), or a time in ISO 8601.",
    ]

    private static let time: JSONValue = [
        "type": "string",
        "description": "ISO 8601: a time to the second, such as 2026-12-10T14:03:00, in this Mac's time zone unless it ends with Z or an offset; or a date alone for the start of that day on this Mac.",
    ]

    private static let readOnly: JSONValue = [
        "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false,
    ]

    /// The tools, in the order an agent is likely to use them.
    static let definitions: [JSONValue] = [
        [
            "name": "search",
            "title": "Search",
            "description": """
            Searches what was on screen and what was said, by words and by meaning, as the app's own search does. \
            Each result is a moment, with the passage of text that led to it and a link to that passage. \
            Give words, apps, sites, a period, people, or any of these together: a result is of one of the apps, one of the sites and the period. Results come best first. \
            On a spoken match (foundBy: speech), app and bundleID describe the screen. playbackBundleID names the app that played the words, when known. \
            An app filter matches only that playback source. A site filter leaves out speech because the recording identifies no tab. \
            With people, the results are about any of them. The messages and calls that list one of their handles, from any of the user's devices, are the system's records: \
            a message to a group they were in is among them, and each has its conversation when the system gave one (a message sent may have none). \
            With words as well, the words are searched in what was on screen and what was said while those took place \
            (during a call, or while the window of a message's conversation was in front on this Mac), and the interactions the words name are found. \
            A result with nameMatch was found by a name of the person, not by a record of the system: \
            the window in front was titled with the name (in: windowTitle), or the text holds the words of the name (in: text). \
            nameIsShared says that the system gave the name with someone else's handle as well, so the name does not say which of them is meant. \
            An interaction has a moment and window only when this Mac recorded its moment. \
            While the app's ranking model is installed, each result has judgedClose: whether a model judged it to answer the query. \
            Those judged so come first; there may be none.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Words, or a description of what was seen."],
                    "apps": [
                        "type": "array", "items": ["type": "string"],
                        "description": "Apps to search in, by name or bundle identifier (see apps).",
                    ],
                    "sites": [
                        "type": "array", "items": ["type": "string"],
                        "description": "Web sites to search in, by host, such as www.example.com or example.com, or by a page's address.",
                    ],
                    "people": [
                        "type": "array", "items": ["type": "string"],
                        "description": "People to search about, each by a handle as the system gave it in a message or call: a phone number, an address, or an app's own identifier of the person. Every handle of the person who has it is searched (see people).",
                    ],
                    "from": time,
                    "to": time,
                    "markers": ["type": "boolean", "description": "Only the moments the user added markers at."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "At most this many results; 20 when not given."],
                ],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
        [
            "name": "timeline",
            "title": "Timeline",
            "description": """
            What happened in a period, in order: which window was in front and when, and when nothing was recorded and why. \
            Ask for more with include: states (spans of kinds such as screenLocked, audioInputInUse, cameraInUse, noInput), \
            events (clicks, keys, typed text, copies, apps launched and quit), speech (what was said).
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "from": time,
                    "to": time,
                    "include": [
                        "type": "array",
                        "items": ["type": "string", "enum": ["windows", "notRecorded", "states", "events", "speech"]],
                        "description": "What to list; windows and notRecorded when not given.",
                    ],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 2000, "description": "At most this many items; 500 when not given."],
                ],
                "required": ["from", "to"],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
        [
            "name": "moment",
            "title": "Moment",
            "description": """
            Everything held about one moment: the text read on screen, the windows on screen, the text of the window in front, \
            what was said, the states that held, and the events and markers within 30 seconds. Give any link or a time. \
            A link to a span, passage or thing goes to the moment search would show for it, and the answer says what the link names.
            """,
            "inputSchema": [
                "type": "object",
                "properties": ["link": linkOrTime],
                "required": ["link"],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
        [
            "name": "moment_image",
            "title": "Moment Image",
            "description": "The picture of the screen recorded at a moment, at its size in points, as PNG. Give any link or a time.",
            "inputSchema": [
                "type": "object",
                "properties": ["link": linkOrTime],
                "required": ["link"],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
        [
            "name": "apps",
            "title": "Apps",
            "description": "The apps recorded in front, most recently used first, with the link and the last moment of each.",
            "inputSchema": ["type": "object", "additionalProperties": false],
            "annotations": readOnly,
        ],
        [
            "name": "people",
            "title": "People",
            "description": """
            The people the user messaged or called or was in a group conversation with, from any of the user's devices, most recent first. The user's own handles are left out. \
            A person is one handle the system gave (a phone number, an address, or an app's own identifier of the person, with that app), \
            or, while the user lets Computer History read their contacts, every handle that one contact card holds, with the card's identifier and name. \
            Handles are never joined by name. Each handle has the name the system last gave with it, its app when it is the app's own, and its last interaction.
            """,
            "inputSchema": ["type": "object", "additionalProperties": false],
            "annotations": readOnly,
        ],
        [
            "name": "devices",
            "title": "Devices",
            "description": """
            The devices of which the library holds records: this Mac, and the user's other devices whose activity macOS reported \
            (the apps in front, what played, Focus, notifications, messages and calls). Each has its identifier and that identifier's scope, \
            the identifiers Apple's sync gave it (aliases), what the system says it is, the name the user gave it, and the period and apps of what is held. \
            A span or event that macOS reported names its device the same way, with its source.
            """,
            "inputSchema": ["type": "object", "additionalProperties": false],
            "annotations": readOnly,
        ],
    ]

    /// What an agent is told about the server before it calls a tool.
    func instructions() async -> String {
        let earliest = (try? await library.statistics())?.earliestDate
        let zone = TimeZone.current
        return """
        This server reads what Computer History recorded on this Mac: the screen, the windows in front, the activity log, \
        and speech. It never changes anything. This Mac's time zone is \(zone.identifier) (\(Self.offset(of: zone))); \
        every time is ISO 8601. \(earliest.map { "The recordings start at \(Self.format($0))." } ?? "Nothing is recorded yet.") \
        Answers name moments, spans, passages and apps with links such as \(scheme)://moment/2026-01-31T09:30:00.000Z. \
        A link stays valid: keep it, give it to moment or moment_image later, or give it to the user, who can open it to see that moment. \
        Apps the user excluded from recording are left out of every answer. \
        Records of the user's other devices that macOS reported carry the device and its identifier (see devices). \
        A device whose identifierScope is account has the same identifier in the answers of every Mac of the account; \
        two Macs' answers also hold one device when an alias's syncIdentifier is the same in both.
        """
    }

    // MARK: Calls

    static let exclusionsChanged: [String: JSONValue] = [
        "content": [["type": "text", "text": "The list of excluded apps changed. Ask again."]],
        "isError": true,
    ]

    /// The result of a call, as the protocol's `CallToolResult`.
    func call(_ name: String, arguments: [String: JSONValue]) async -> [String: JSONValue] {
        // Check the result for direct callers too. The connection keeps its
        // own earlier revision until it has written the complete reply.
        let revision = exclusions.revision
        let answer = await perform(name, arguments: arguments)
        return exclusions.revision == revision ? answer : Self.exclusionsChanged
    }

    private func perform(_ name: String, arguments: [String: JSONValue]) async -> [String: JSONValue] {
        do {
            switch name {
            case "search": return Self.text(try await search(arguments))
            case "timeline": return Self.text(try await timeline(arguments))
            case "moment": return Self.text(try await moment(arguments))
            case "moment_image": return try await momentImage(arguments)
            case "apps": return Self.text(try await apps())
            case "people": return Self.text(try await listPeople())
            case "devices": return Self.text(try await devices())
            default: throw Refusal("Unknown tool: \(name)")
            }
        } catch let refusal as Refusal {
            return ["content": [["type": "text", "text": .string(refusal.message)]], "isError": true]
        } catch {
            return ["content": [["type": "text", "text": .string("The library could not be read: \(error.localizedDescription)")]], "isError": true]
        }
    }

    private static func text(_ value: JSONValue) -> [String: JSONValue] {
        ["content": [["type": "text", "text": .string(String(decoding: value.encoded(), as: UTF8.self))]], "isError": false]
    }

    // MARK: search

    func search(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let text = arguments["query"]?.string ?? ""
        let excluded = exclusions.current
        var query = SearchQuery(text: text, isLimitedToMarked: arguments["markers"]?.bool ?? false, excluded: ExcludedApps(excluded))
        if let apps = arguments["apps"]?.array, !apps.isEmpty {
            query.bundleIDs = try await bundleIDs(of: apps.compactMap(\.string)).subtracting(excluded)
            guard !query.bundleIDs.isEmpty else { return ["results": []] }
        }
        if let sites = arguments["sites"]?.array, !sites.isEmpty {
            query.hosts = try await hosts(of: sites.compactMap(\.string))
        }
        if let people = arguments["people"]?.array, !people.isEmpty {
            query.people = try await searchPeople(of: people.compactMap(\.string))
        }
        query.period = try Self.period(arguments)
        guard !query.isEmpty else { throw Refusal("Give a query, apps, sites, a period (from, to), people or markers.") }
        let limit = Self.integer(arguments["limit"], default: 20, in: 1...100)
        let related: (@concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [RelatedEntry])? = semanticIndex.map { index in
            { @concurrent @Sendable limit, scope in try await index.related(to: text, limit: limit, among: { try await scope()?.entries }) }
        }
        let pictures: (@concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [PictureMatch])? = pictureSearch.map { search in
            { @concurrent @Sendable limit, scope in try await search.matches(for: text, in: scope, limit: limit) }
        }
        let excludedApps = query.excluded.identifiers
        var found = try await library.search(query, limit: limit * 2, related: related, pictures: pictures)
        var isJudged = false
        if !query.terms.isEmpty, !query.isLimitedToMarked, let ranked = try await reranker?.rerank(found, query: text, in: library) {
            found = ranked
            isJudged = true
        }
        var kept: [SearchResult] = []
        for result in found where kept.count < limit {
            if let app = ExcludedApps.reportedIdentifier(result.interaction?.value.bundleID), query.excluded.isExcluded(app) { continue }
            if let frame = result.frame {
                guard !excludedApps.contains(frame.bundleID.lowercased()), try await !showsExcludedApp(at: frame.date, excluded) else { continue }
            }
            kept.append(result)
        }
        let own = kept.contains { $0.interaction != nil } ? try await library.ownHandles() : []
        let hashes = try await library.passageHashes(identifiers: kept.compactMap(\.passageID))
        let texts = Dictionary(uniqueKeysWithValues: try await library.passages(identifiers: Array(hashes.keys)).map { ($0.id, $0.text) })
        return ["results": .array(kept.map { result in
            var item: [String: JSONValue] = ["time": .string(Self.format(result.date))]
            if let frame = result.frame {
                item["moment"] = link(.moment(of: result.date))
                item["app"] = .string(frame.appName)
                item["bundleID"] = .string(frame.bundleID)
                item["window"] = JSONValue(frame.windowTitle)
                item["url"] = JSONValue(frame.url)
            }
            if let interaction = result.interaction {
                item["interaction"] = Self.description(of: interaction, own: own)
            }
            if let match = result.nameMatch {
                item["nameMatch"] = [
                    "name": .string(match.name.name), "in": match.place == .windowTitle ? "windowTitle" : "text",
                    "nameIsShared": .bool(match.name.isShared),
                ]
            }
            if let passageID = result.passageID, let hash = hashes[passageID], let text = texts[passageID] {
                item["passage"] = ["link": link(.passage(hash)), "text": Self.cut(text, to: Self.excerptLength)]
            }
            if case .speech = result.id {
                item["foundBy"] = "speech"
                if let app = result.playbackBundleID { item["playbackBundleID"] = .string(app) }
            } else if result.pictureBox != nil {
                item["foundBy"] = "picture"
            }
            if isJudged { item["judgedClose"] = .bool(result.isJudgedClose) }
            return .object(item)
        })]
    }

    /// What an interaction is, as search gives it: what it was, by whom and to whom, in which
    /// app and conversation, and how long a call lasted when the system said. The people
    /// are every handle the record lists but the user's own.
    /// - Parameter own: The user's own handles (`Library.ownHandles()`).
    private static func description(of interaction: InteractionRecord, own: Set<PersonHandle>) -> JSONValue {
        let value = interaction.value
        let others = zip(value.entities.filter { $0.type == "PersonHandle" }, value.participantHandles).filter { !own.contains($1) }
        var description: [String: JSONValue] = [
            "title": .string(value.title), "type": .string(value.type), "bundleID": JSONValue(value.bundleID), "direction": JSONValue(value.direction),
            "people": .array(others.map { entity, _ in
                ["role": .string(entity.role), "handle": JSONValue(entity.identifier), "name": JSONValue(entity.name)]
            }),
        ]
        if let conversation = value.conversationIdentifier { description["conversation"] = .string(conversation) }
        if let group = value.groupName { description["group"] = .string(group) }
        if let end = interaction.endDate { description["end"] = .string(format(end)) }
        return .object(description)
    }

    /// The people given by handle: each person who has one of the handles, with every handle
    /// of theirs (`PeopleDirectory`). A handle is compared as the system gave it, without case.
    private func searchPeople(of names: [String]) async throws -> [SearchPerson] {
        let people = try await shownPeople()
        var found: [SearchPerson] = []
        for name in names {
            let matches = people.filter { $0.handles.contains { $0.handle.identifier.caseInsensitiveCompare(name) == .orderedSame } }
            guard !matches.isEmpty else { throw Refusal("No message or call with \(name) was recorded. The people tool lists those that were.") }
            for person in matches.map({ SearchPerson(handles: Set($0.personHandles), name: $0.card?.name) }) where !found.contains(person) {
                found.append(person)
            }
        }
        return found
    }

    /// The people, without the handles known only from apps the user excluded.
    private func shownPeople() async throws -> [Person] {
        let excluded = Set(exclusions.current.map { $0.lowercased() })
        let people = try await people.people()
        guard !excluded.isEmpty else { return people }
        let apps = try await library.personHandleApps()
        return people.compactMap { person in
            let handles = person.handles.filter { record in apps[record.handle].map { !$0.isSubset(of: excluded) } ?? true }
            return handles.isEmpty ? nil : Person(handles: handles, card: person.card)
        }
    }

    /// The bundle identifiers of apps given by name or by identifier.
    private func bundleIDs(of names: [String]) async throws -> Set<String> {
        let recorded = try await library.applications()
        var found = Set<String>()
        for name in names {
            let matches = recorded.filter { $0.bundleID == name || $0.name?.localizedCaseInsensitiveCompare(name) == .orderedSame }
            guard !matches.isEmpty else { throw Refusal("No app named \(name) was recorded. The apps tool lists those that were.") }
            found.formUnion(matches.map(\.bundleID))
        }
        return found
    }

    /// The hosts of sites given by host, by the site's name without "www.", or by a page's address.
    private func hosts(of names: [String]) async throws -> Set<String> {
        let recorded = try await library.sites().map(\.host)
        var found = Set<String>()
        for name in names {
            let host = SiteRecord.host(of: name) ?? name.lowercased()
            let matches = recorded.filter { $0 == host || SiteRecord.name(of: $0) == SiteRecord.name(of: host) }
            guard !matches.isEmpty else { throw Refusal("No page of \(name) was recorded in front.") }
            found.formUnion(matches)
        }
        return found
    }

    // MARK: timeline

    func timeline(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        guard let period = try Self.period(arguments), arguments["from"] != nil, arguments["to"] != nil else {
            throw Refusal("Give the period as from and to.")
        }
        let include = Set(arguments["include"]?.array?.compactMap(\.string) ?? ["windows", "notRecorded"])
        let limit = Self.integer(arguments["limit"], default: 500, in: 1...2000)
        let excluded = exclusions.current
        var items: [(date: Date, item: JSONValue)] = []
        let devices = try await deviceRecords()
        let hidden = try await excludedStretches(from: period.start, to: period.end, excluded)
        for span in try await library.spans(from: period.start, to: period.end) where !Self.names(excluded, span.identifier, span.value) {
            guard !Self.isOfNoApp(span.identifier, span.value) || !hidden.contains(where: { $0.contains(span.startDate) }) else { continue }
            let isWindow = span.kind == SpanRecord.windowKind
            let window = isWindow ? try? JSONDecoder().decode(WindowValue.self, from: Data(span.value.utf8)) : nil
            let wanted = switch span.kind {
            case SpanRecord.windowKind: include.contains("windows") && window?.isFront == true
            case SpanRecord.unavailableKind: include.contains("notRecorded")
            case SpanRecord.speechKind: include.contains("speech")
            default: include.contains("states")
            }
            guard wanted else { continue }
            items.append((span.startDate, try await describe(span, window: window, devices: devices)))
        }
        if include.contains("events") {
            for event in try await library.events(from: period.start, to: period.end) where !Self.names(excluded, event.identifier, event.value) {
                guard !Self.isOfNoApp(event.identifier, event.value) || !hidden.contains(where: { $0.contains(event.date) }) else { continue }
                items.append((event.date, Self.describe(event, devices: devices)))
            }
        }
        items.sort { $0.date < $1.date }
        var answer: [String: JSONValue] = [
            "from": .string(Self.format(period.start)), "to": .string(Self.format(period.end)),
            "items": .array(items.prefix(limit).map(\.item)),
        ]
        if items.count > limit {
            answer["truncated"] = .string("\(items.count - limit) more items; ask for a shorter period or a higher limit.")
        }
        return .object(answer)
    }

    // MARK: moment

    func moment(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let link = try Self.link(arguments["link"], scheme: scheme)
        let excluded = exclusions.current
        let devices = try await deviceRecords()
        var answer: [String: JSONValue] = [:]
        var passageDate: Date?
        // What the link names comes first, then the moment it goes to.
        switch link {
        case .moment:
            break
        case .span(let uuid):
            guard let span = try await library.span(uuid: uuid), !Self.names(excluded, span.identifier, span.value) else {
                throw Refusal("Nothing in the library has this link any more.")
            }
            let window = span.kind == SpanRecord.windowKind ? try? JSONDecoder().decode(WindowValue.self, from: Data(span.value.utf8)) : nil
            answer["span"] = try await describe(span, window: window, devices: devices)
        case .passage(let hash):
            guard let passage = try await library.passage(hash: hash, excluding: ExcludedApps(excluded)), let last = passage.lastDate else { throw Refusal("Nothing in the library has this link any more.") }
            passageDate = last
            answer["passage"] = [
                "link": self.link(link), "text": Self.cut(passage.text, to: Self.textBudget),
                "first": JSONValue(passage.firstDate.map(Self.format)), "last": JSONValue(passage.lastDate.map(Self.format)),
            ]
        case .app(let bundleID):
            guard !excluded.contains(bundleID) else { throw Refusal("Nothing in the library has this link any more.") }
        case .site, .page, .file:
            break
        }
        let date: Date
        if let passageDate {
            date = passageDate
        } else {
            guard let linked = try await library.date(of: link) else { throw Refusal("Nothing in the library has this link any more.") }
            date = linked
        }
        let moment = try await library.moment(at: date)
        let showsExcluded = moment.windows.contains { excluded.contains($0.value.bundleID) }
            || moment.frame.map { excluded.contains($0.reference.bundleID) } == true
        // What a link to anything but a time leads to could be of the excluded app.
        if showsExcluded, link.kind != "moment" { throw Refusal("Nothing in the library has this link any more.") }
        // A link to anything but a time leads to a frame's time, which the frame's own link keeps.
        answer["moment"] = self.link(link.kind == "moment" ? .moment(date) : .moment(of: date))
        answer["time"] = .string(Self.format(date))
        if let frame = moment.frame {
            var shown: [String: JSONValue] = [
                "moment": self.link(.moment(of: frame.reference.date)),
                "time": .string(Self.format(frame.reference.date)),
            ]
            if showsExcluded {
                shown["hidden"] = "The screen at this moment showed an app the user excluded from recording."
            } else {
                shown["app"] = .string(frame.reference.appName)
                shown["bundleID"] = .string(frame.reference.bundleID)
                shown["window"] = JSONValue(frame.reference.windowTitle)
                shown["url"] = JSONValue(frame.reference.url)
                // A frame that waits to be read again keeps the text it was read with before.
                switch frame.textState {
                case _ where frame.text != nil, .read: shown["text"] = Self.text(of: frame.text)
                case .notRead, .unfinished: shown["text"] = "Not read yet."
                case .unreadable: shown["text"] = "Could not be read."
                }
            }
            answer["screen"] = .object(shown)
        } else {
            answer["screen"] = "No screen was recorded at or near this moment."
        }
        answer["windows"] = .array(try await moment.windows.filter { !excluded.contains($0.value.bundleID) }.asyncMap {
            try await describe($0.span, window: $0.value, devices: devices)
        })
        if let windowText = moment.windowText, !Self.names(excluded, windowText.span.identifier, windowText.span.value) {
            var text = Self.text(of: windowText.text).object ?? [:]
            if windowText.isTruncated { text["readUntil"] = "The app's text was read up to a limit; there was more." }
            answer["windowText"] = .object(text)
        }
        // While an excluded app was on screen, what names no app (typed text, keys, what was
        // selected or copied, what was said) may be of it, and is left out.
        let others = moment.spans.filter {
            $0.kind != SpanRecord.windowKind && $0.kind != WindowContentSource.kind && !Self.names(excluded, $0.identifier, $0.value)
                && !(showsExcluded && Self.isOfNoApp($0.identifier, $0.value))
        }
        answer["states"] = .array(try await others.asyncMap { try await describe($0, window: nil, devices: devices) })
        // What an excluded app played is its own, whatever is on screen.
        let speech = moment.speech.filter { !Self.names(excluded, $0.span.identifier, $0.span.value) }
        answer["speech"] = .array(try await (showsExcluded ? [] : speech).asyncMap { speech in
            var item = try await describe(speech.span, window: nil, devices: devices).object ?? [:]
            item["text"] = Self.text(of: speech.text)
            return .object(item)
        })
        answer["events"] = .array(moment.events.filter { !Self.names(excluded, $0.identifier, $0.value) && !(showsExcluded && Self.isOfNoApp($0.identifier, $0.value)) }.map { Self.describe($0, devices: devices) })
        answer["markers"] = .array(moment.markers.map { .string(Self.format($0)) })
        return .object(answer)
    }

    func momentImage(_ arguments: [String: JSONValue]) async throws -> [String: JSONValue] {
        let link = try Self.link(arguments["link"], scheme: scheme)
        let excluded = exclusions.current
        guard let date = try await library.date(of: link), let frame = try await library.frame(at: date) else {
            throw Refusal("No screen was recorded at or near this moment.")
        }
        guard !excluded.contains(frame.bundleID), try await !showsExcludedApp(at: frame.date, excluded) else {
            throw Refusal("The screen at this moment showed an app the user excluded from recording.")
        }
        // The checks above are of this frame alone, so no other picture of its movie may stand in for it.
        guard let image = try? await imageProvider.image(for: frame, requireExactSample: true),
              let png = Self.png(of: image, scale: frame.scale ?? 1) else {
            throw Refusal("The picture could not be made.")
        }
        let caption: JSONValue = [
            "moment": self.link(.moment(of: frame.date)), "time": .string(Self.format(frame.date)),
            "app": .string(frame.appName), "window": JSONValue(frame.windowTitle),
        ]
        return [
            "content": [
                ["type": "image", "data": .string(png.base64EncodedString()), "mimeType": "image/png"],
                ["type": "text", "text": .string(String(decoding: caption.encoded(), as: UTF8.self))],
            ],
            "isError": false,
        ]
    }

    // MARK: apps

    func apps() async throws -> JSONValue {
        let excluded = exclusions.current
        var apps: [JSONValue] = []
        for app in try await library.applications() where !app.bundleID.isEmpty && !excluded.contains(app.bundleID) {
            let last = try await library.date(of: .app(bundleID: app.bundleID))
            apps.append([
                "app": .string(app.name ?? app.bundleID), "bundleID": .string(app.bundleID), "link": link(.app(bundleID: app.bundleID)),
                "last": JSONValue(last.map(Self.format)),
            ])
        }
        return ["apps": .array(apps)]
    }

    // MARK: people

    func listPeople() async throws -> JSONValue {
        ["people": .array(try await shownPeople().map { person in
            var item: [String: JSONValue] = [
                "name": JSONValue(person.name), "last": .string(Self.format(person.lastDate)),
                "handles": .array(person.handles.map { record in
                    [
                        "handle": .string(record.handle.identifier), "app": JSONValue(record.handle.app), "name": JSONValue(record.name),
                        "last": .string(Self.format(record.lastDate)),
                    ]
                }),
            ]
            if let card = person.card { item["contact"] = ["identifier": .string(card.identifier), "name": JSONValue(card.name)] }
            return .object(item)
        })]
    }

    // MARK: devices

    func devices() async throws -> JSONValue {
        let excluded = exclusions.current
        let reported = Dictionary(uniqueKeysWithValues: try await library.reportedDevices().map { ($0.device.id, $0) })
        return ["devices": .array(try await library.devices().map { device in
            var item = Self.describe(device).object ?? [:]
            if let reported = reported[device.id] {
                item["first"] = .string(Self.format(reported.interval.start))
                item["last"] = .string(Self.format(reported.interval.end))
                item["reportedRecords"] = .number(Double(reported.recordCount))
                item["apps"] = .array(reported.applications.filter { !excluded.contains($0) }.map { .string($0) })
            }
            return .object(item)
        })]
    }

    // MARK: Describing records

    private func deviceRecords() async throws -> [Int64: DeviceRecord] {
        Dictionary(uniqueKeysWithValues: try await library.devices().map { ($0.id, $0) })
    }

    /// A device by its identifiers, each with its scope, so that an agent that reads the
    /// libraries of several Macs of one account can tell when two of them hold one device:
    /// by the same `identifier`, or by an alias that one library holds and another names the
    /// device by.
    static func describe(_ device: DeviceRecord) -> JSONValue {
        var item: [String: JSONValue] = [:]
        if let messaging = device.messagingIdentifier {
            item["identifier"] = .string(messaging)
            item["identifierScope"] = "account"
            item["identifierMeaning"] = "The identifier Apple's messaging gives the device. Every Mac on the same account gives the same one, and it stays when the device is updated or restored."
        } else if let hardware = device.identifier {
            item["identifier"] = .string(hardware)
            item["identifierScope"] = "thisMac"
            item["identifierMeaning"] = "The hardware identifier of a Mac that Computer History recorded on. Other Macs of the account know this Mac by its aliases."
        } else if let sync = device.syncIdentifier {
            item["identifier"] = .string(sync)
            item["identifierScope"] = "accountUntilReset"
            item["identifierMeaning"] = "The identifier Apple's sync gives the device. Every Mac on the same account gives the same one, but the device makes a new one at some updates and restores; no lasting identifier is known for it yet."
        }
        if device.messagingIdentifier != nil, let hardware = device.identifier { item["hardwareIdentifier"] = .string(hardware) }
        if !device.aliases.isEmpty {
            item["aliases"] = .array(device.aliases.map { alias in
                var entry: [String: JSONValue] = ["syncIdentifier": .string(alias.syncIdentifier)]
                entry["systemBuild"] = JSONValue(alias.systemBuild)
                entry["lastSync"] = alias.lastSyncDate.map { .string(format($0)) } ?? .null
                return .object(entry.filter { $0.value != .null })
            })
        }
        item["platform"] = JSONValue(device.platform)
        item["systemBuild"] = JSONValue(device.systemBuild)
        item["model"] = JSONValue(device.model)
        item["name"] = JSONValue(device.label)
        return .object(item.filter { $0.value != .null })
    }

    private func link(_ link: LibraryLink) -> JSONValue {
        .string(link.url(scheme: scheme).absoluteString)
    }

    private func describe(_ span: SpanRecord, window: WindowValue?, devices: [Int64: DeviceRecord]) async throws -> JSONValue {
        var item: [String: JSONValue] = [
            "link": link(.span(span.uuid)), "kind": .string(span.kind),
            "start": .string(Self.format(span.startDate)), "end": JSONValue(span.endDate.map(Self.format)),
        ]
        if span.isImported {
            item["source"] = .string(span.source)
            item["device"] = devices[span.deviceID].map(Self.describe) ?? .null
        }
        if span.resolution > 0 { item["within"] = .number(span.resolution) }
        if let window {
            item["app"] = .string(window.applicationName)
            item["bundleID"] = .string(window.bundleID)
            item["window"] = JSONValue(window.title)
            item["url"] = JSONValue(window.url)
            item["document"] = JSONValue(window.document)
            item["front"] = .bool(window.isFront)
        } else {
            item["identifier"] = JSONValue(span.identifier)
            if let value = try? JSONDecoder().decode(JSONValue.self, from: Data(span.value.utf8)), value != [:] { item["value"] = value }
        }
        // An end of null says the span still holds; other empty fields are left out.
        return .object(item.filter { $0.value != .null || $0.key == "end" })
    }

    private static func describe(_ event: EventRecord, devices: [Int64: DeviceRecord]) -> JSONValue {
        var item: [String: JSONValue] = ["kind": .string(event.kind), "time": .string(format(event.date))]
        if event.isImported {
            item["source"] = .string(event.source)
            item["device"] = devices[event.deviceID].map(describe) ?? .null
        }
        item["identifier"] = JSONValue(event.identifier)
        if let value = try? JSONDecoder().decode(JSONValue.self, from: Data(event.value.utf8)), value != [:] { item["value"] = value }
        return .object(item.filter { $0.value != .null })
    }

    /// A reading's passages, each with its part, cut to the budget all together.
    private static func text(of reading: TextReading?) -> JSONValue {
        guard let reading, !reading.passages.isEmpty else { return "No text was found." }
        var left = textBudget
        var passages: [JSONValue] = []
        for passage in reading.passages {
            guard left > 0 else { break }
            passages.append(["part": .string(name(of: passage.part)), "text": cut(passage.text, to: left)])
            left -= passage.text.count
        }
        var answer: [String: JSONValue] = ["passages": .array(passages)]
        if left < 0 { answer["cut"] = .string("The text was cut at \(textBudget) characters.") }
        return .object(answer)
    }

    private static func name(of part: TextReading.Part) -> String {
        switch part {
        case .title: "title"
        case .frontWindow: "frontWindow"
        case .elsewhere: "elsewhere"
        case .address: "address"
        case .document: "document"
        case .speech: "speech"
        case .playing: "playing"
        }
    }

    // MARK: Privacy

    /// Whether a window of an excluded app was on screen at the moment.
    private func showsExcludedApp(at date: Date, _ excluded: Set<String>) async throws -> Bool {
        try await library.excludedWindow(from: date, to: date, excluding: Set(excluded.map { $0.lowercased() })) != nil
    }

    /// The stretches of a period in which a window of an excluded app was in front.
    private func excludedStretches(from start: Date, to end: Date, _ excluded: Set<String>) async throws -> [Range<Date>] {
        guard !excluded.isEmpty else { return [] }
        return try await library.spans(from: start, to: end, kinds: [SpanRecord.windowKind]).compactMap { span in
            guard Self.names(excluded, span.identifier, span.value),
                  (try? JSONDecoder().decode(WindowValue.self, from: Data(span.value.utf8)))?.isFront == true else { return nil }
            return span.startDate..<max(span.startDate, span.endDate ?? .distantFuture)
        }
    }

    /// Whether a span or an event names no app at all, so that only its time tells whose it is.
    static func isOfNoApp(_ identifier: String?, _ value: String) -> Bool {
        identifier == nil && !value.contains("undleID")
    }

    /// Whether a span's or an event's identifier or value names an excluded app: as its
    /// `bundleID` or `parentBundleID` (the app a helper plays for), at any depth, or as its
    /// identifier.
    static func names(_ excluded: Set<String>, _ identifier: String?, _ value: String) -> Bool {
        guard !excluded.isEmpty else { return false }
        func matches(_ app: String) -> Bool { excluded.contains { $0.caseInsensitiveCompare(app) == .orderedSame } }
        if let identifier, matches(identifier) { return true }
        guard value.contains("undleID"), let json = try? JSONDecoder().decode(JSONValue.self, from: Data(value.utf8)) else { return false }
        func holds(_ value: JSONValue) -> Bool {
            switch value {
            case .object(let object):
                for key in ["bundleID", "parentBundleID"] {
                    if let bundleID = object[key]?.string, matches(bundleID) { return true }
                }
                return object.values.contains(where: holds)
            case .array(let array): return array.contains(where: holds)
            default: return false
            }
        }
        return holds(json)
    }

    // MARK: Arguments

    private static func link(_ value: JSONValue?, scheme: String) throws -> LibraryLink {
        guard let text = value?.string?.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
            throw Refusal("Give a link from another answer, or a time in ISO 8601.")
        }
        if let url = URL(string: text), let link = LibraryLink(url: url, scheme: scheme) { return link }
        if let date = LibraryLink.date(from: text) { return .moment(date) }
        throw Refusal("\(text) is neither a link of this library (\(scheme)://…) nor a time in ISO 8601.")
    }

    private static func period(_ arguments: [String: JSONValue]) throws -> DateInterval? {
        func date(_ key: String) throws -> Date? {
            guard let value = arguments[key] else { return nil }
            guard let text = value.string, let date = LibraryLink.date(from: text) else {
                throw Refusal("\(key) is not a time in ISO 8601, such as 2026-12-10T14:03:00.")
            }
            return date
        }
        let start = try date("from")
        let end = try date("to")
        guard start != nil || end != nil else { return nil }
        let interval = (start ?? .distantPast, end ?? Date())
        guard interval.0 <= interval.1 else { throw Refusal("from comes after to.") }
        return DateInterval(start: interval.0, end: interval.1)
    }

    /// A number brought into the range before it is made an `Int`, which a number past
    /// `Int`'s own range, such as 1e300, cannot be made.
    private static func integer(_ value: JSONValue?, default defaultValue: Int, in range: ClosedRange<Int>) -> Int {
        guard let number = value?.number else { return defaultValue }
        return Int(min(max(number, Double(range.lowerBound)), Double(range.upperBound)))
    }

    // MARK: Formats

    /// A time in ISO 8601 in this Mac's time zone, to the millisecond.
    static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    private static func offset(of zone: TimeZone) -> String {
        let seconds = zone.secondsFromGMT()
        return String(format: "UTC%@%02d:%02d", seconds < 0 ? "-" : "+", abs(seconds) / 3600, abs(seconds) % 3600 / 60)
    }

    private static func cut(_ text: String, to length: Int) -> JSONValue {
        text.count <= length ? .string(text) : .string(String(text.prefix(length)) + "…")
    }

    /// The picture at its size in points, as PNG.
    static func png(of image: CGImage, scale: Double) -> Data? {
        let width = max(1, Int((Double(image.width) / max(scale, 1)).rounded()))
        let height = max(1, Int((Double(image.height) / max(scale, 1)).rounded()))
        var picture = image
        if width != image.width || height != image.height {
            guard let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return nil }
            picture = scaled
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, picture, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

nonisolated extension Sequence {
    /// The elements mapped in order, one after another.
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var results: [T] = []
        for element in self { results.append(try await transform(element)) }
        return results
    }
}
