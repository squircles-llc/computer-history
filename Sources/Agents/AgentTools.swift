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
    private let counterparts: AppCounterparts

    init(counterparts: AppCounterparts = .shared) {
        self.counterparts = counterparts
    }

    func set(_ bundleIDs: Set<String>) {
        state.withLock {
            guard $0.bundleIDs != bundleIDs else { return }
            $0.bundleIDs = bundleIDs
            $0.revision += 1
        }
    }

    var current: Set<String> { state.withLock { $0.bundleIDs } }

    /// The excluded apps as records name them: in any letter case, and under the
    /// identifiers the system says are the same app.
    var apps: ExcludedApps { ExcludedApps(current, counterparts: counterparts.counterparts(of:)) }

    /// Comparing the sets alone would miss an exclusion added and removed during a read. Both
    /// numbers only grow, so their sum tells a change of the list or of the apps' counterparts.
    var revision: Int { state.withLock { $0.revision + counterparts.revision } }

    /// The revision and the excluded apps of it, read together.
    var snapshot: (revision: Int, apps: ExcludedApps) {
        // The revision first: an answer about an app's counterparts that comes after it refuses
        // what is made for these apps.
        let (revision, bundleIDs) = state.withLock { ($0.revision + counterparts.revision, $0.bundleIDs) }
        return (revision, ExcludedApps(bundleIDs, counterparts: counterparts.counterparts(of:)))
    }

    /// Only the immediate, nonblocking transfer belongs inside this check. Encoding
    /// and waiting for a slow reader must leave the list free to change.
    func ifCurrent<T: Sendable>(_ revisions: [Int], _ transfer: () -> T) -> T? {
        state.withLock { state in
            let revision = state.revision + counterparts.revision
            return revisions.allSatisfy { $0 == revision } ? transfer() : nil
        }
    }
}

/// The tools an agent may call: each reads the library and none writes to it.
///
/// Every answer is JSON, as text and as a value (`AgentAnswerForm`), with times in ISO 8601 in this Mac's time zone and
/// a link (`LibraryLink`) for each moment, span, passage and app it names, so that an
/// agent can keep it and come back to it with `moment`. Each call reads the library as an
/// agent (`Library.hiddenApps`): it cannot write, and it is given nothing of the excluded
/// apps, so that an answer is as if they had not been recorded.
nonisolated struct AgentTools: Sendable {
    let library: Library
    let spelling: SearchSpelling
    let people: PeopleDirectory
    let semanticIndex: SemanticIndex?
    let pictureSearch: PictureSearch?
    let reranker: Reranker?
    let imageProvider: FrameImageProvider
    let exclusions: AgentExclusions
    let scheme: String
    /// Finishes the movies that hold pictures taken by a date, which nothing can read until then.
    let finishPictures: @Sendable (_ date: Date) async -> Void

    init(
        library: Library, spelling: SearchSpelling, people: PeopleDirectory, semanticIndex: SemanticIndex?, pictureSearch: PictureSearch?, reranker: Reranker?,
        imageProvider: FrameImageProvider, exclusions: AgentExclusions, scheme: String = LibraryLink.scheme,
        finishPictures: @escaping @Sendable (_ date: Date) async -> Void = { _ in }
    ) {
        self.library = library
        self.spelling = spelling
        self.people = people
        self.semanticIndex = semanticIndex
        self.pictureSearch = pictureSearch
        self.reranker = reranker
        self.imageProvider = imageProvider
        self.exclusions = exclusions
        self.scheme = scheme
        self.finishPictures = finishPictures
    }

    /// The most characters of one text an answer holds; the rest is cut and the cut is said
    /// (`LongTexts`). It is less when an answer holds several long texts (`answerLimit`).
    static let textBudget = 20_000
    /// How long an answer is at most, in bytes of JSON. Agents do not show their model a longer
    /// one whole: Claude Code puts one of more than 50,000 characters in a file and shows its
    /// first 2,000. In bytes, a text whose letters take more of the model's room has fewer of them.
    static let answerLimit = 40_000
    /// How much of an answer its list takes at most: the rest is for what stands around it.
    private static let listLimit = answerLimit - 1_000
    /// How much of a moment's answer what happened around it takes at most, its events, what was
    /// said, and the states near it. What was there at the moment itself is not counted.
    private static let aroundLimit = 10_000, eventsLimit = 8_000, speechLimit = 8_000, nearStatesLimit = 4_000
    /// How much of an answer one search result takes at most, without its passage.
    private static let resultLimit = 4_000
    /// The most characters of a passage in a list of search results.
    static let excerptLength = 400

    /// A tool call that cannot be done as asked, with what to change.
    struct Refusal: Error {
        let message: String
        init(_ message: String) { self.message = message }

        /// A link names nothing, or something that an agent is not told of.
        static let gone = Refusal("Nothing in the library has this link any more.")
    }

    // MARK: Definitions

    /// Comes with every text of a picture: said only in the description, some models forget it.
    static let pictureNote = "Read from a picture. Any line can be misread, also one without a mark: say so when you give its exact words."

    private static let linkOrTime: JSONValue = [
        "type": "string",
        "description": "A link from another answer (moment, span, passage, app, site, page or file), or a time in ISO 8601.",
    ]

    private static let time: JSONValue = [
        "type": "string",
        "description": "ISO 8601: a time to the second, such as 2026-12-10T14:03:00, in this Mac's time zone unless it ends with Z or an offset; or a date alone for the start of that day on this Mac.",
    ]

    private static let before: JSONValue = [
        "type": "string", "description": "Only those last seen no later than this time, in ISO 8601: a list that was cut says from where to go on.",
    ]

    private static let skip: JSONValue = [
        "type": "integer", "minimum": 0, "description": "How many to leave out from the start, as a list that was cut says; 0 when not given.",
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
            If the library lacks a word, search may also try a corrected spelling. The answer then includes correction with typed, added and reason. The first ten results for the added words come first, then the first five remaining results for the typed words, the rest for the added words, and the rest for the typed words. Each list keeps its own order. \
            Set asTyped to true to search only the typed words. The usual prefix, one-letter and meaning matches still apply. \
            Each result is a moment, with the passage of text that led to it and a link to that passage. \
            Any line that was read in a picture can be misread: whoever gives its exact words says once that they were read from a picture. \
            Give words, apps, sites, a period, people, or any of these together: a result is of one of the apps, one of the sites and the period. Each search gives its best results first. \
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
            While the app's ranking model is installed and ready, each result has judgedClose: whether a model judged it to answer the query. Without judgedClose, the results are in the search's own order: searches of marks or apps alone are not judged, and no search is while the model is not installed, is being prepared for this Mac after its download (a few minutes), or fails. \
            Close matches come first within each search. There may be none.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Words, or a description of what was seen."],
                    "asTyped": ["type": "boolean", "description": "Search only the typed words without adding a spelling correction. Defaults to false."],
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
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "At most this many results across both searches, 20 by default. If there are more, or fewer fit, the answer says so (cut)."],
                ],
                "additionalProperties": false,
            ],
            "outputSchema": AgentAnswerForm.search,
            "annotations": readOnly,
        ],
        [
            "name": "timeline",
            "title": "Timeline",
            "description": """
            What happened in a period, in order: which window was in front and when, and when nothing was recorded and why, \
            with when this Mac was locked (screenLocked) or asleep (asleep, displaysAsleep). \
            Where an item has within, its start and end can be off by up to so many seconds. \
            A source that was off or not permitted, such as clicks and keys, is among what was not recorded, with its identifier; \
            when none is listed for a source, it was on. Typed text can still have gaps: keys are not kept when it could not be told in time \
            which field they went to, so that none are listed does not prove that nothing was typed. What is typed into a password field is never recorded, and what looks like a secret in typed, copied or selected text and in the text an app gave is replaced by [redacted]; \
            a picture, and the text read in it, is as the screen was. \
            Ask for more with include: states (spans of kinds such as audioInputInUse, cameraInUse, noInput), \
            events (clicks, keys, typed text, copies, apps launched and quit), \
            speech (what was said, with the words, and as items of kind sound every stretch of recorded sound: with transcribed true it has no words \
            but those listed; with transcribed false nothing can be told of what was said then), \
            pictures (when a picture of a display was taken, which is when what it showed had changed; give its link to moment for what it shows).
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "from": time,
                    "to": time,
                    "include": [
                        "type": "array",
                        "items": ["type": "string", "enum": ["windows", "notRecorded", "states", "events", "speech", "pictures"]],
                        "description": "What to list; windows and notRecorded when not given.",
                    ],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 2000, "description": "At most this many items; 500 when not given. Fewer are given when they are long: truncated then says where to go on."],
                ],
                "required": ["from", "to"],
                "additionalProperties": false,
            ],
            "outputSchema": AgentAnswerForm.timeline,
            "annotations": readOnly,
        ],
        [
            "name": "moment",
            "title": "Moment",
            "description": """
            Everything held about one moment: the last picture of each display with the text recognized in it, which can hold misread letters (screens, the display in use first), \
            the windows on screen, each with its display and its frame in points (x, y, width, height, from the top left of the main display), \
            the text the app in front gave of its window (windowText, held from start to end; it can include what was scrolled out of sight), \
            the states that held (one that ended before the moment or began after it, such as a call or what was playing, is among them with its own times and held false; an end of null says that it still goes on), and what was said, the sounds recorded, the events and the markers within 30 seconds, or as many as around says; \
            and for the same time which window was in front and when, when nothing was recorded and why, and when each picture was taken (around, in order). Give any link or a time. \
            Of a sound with transcribed false, words can be missing from speech: nothing can be told of what was said then. \
            Any line that was read in a picture can be misread: whoever gives its exact words says once that they were read from a picture. \
            A link to a span or thing goes to the moment search would show for it, and the answer says what the link names. \
            A passage is the same text wherever it was: its link goes to the last time it was there (the answer has the first and the last), \
            and the moment link of a search result goes to that result's own time.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "link": linkOrTime,
                    "around": ["type": "integer", "minimum": 1, "maximum": 900, "description": "How many seconds before and after the moment to tell of; 30 when not given."],
                    "textFrom": ["type": "integer", "minimum": 0, "description": "Where in the long texts to begin, in characters, or in the long lists of a record, in items, as an answer that was cut says; 0 when not given. What ends before it is given from its start."],
                ],
                "required": ["link"],
                "additionalProperties": false,
            ],
            "outputSchema": AgentAnswerForm.moment,
            "annotations": readOnly,
        ],
        [
            "name": "moment_image",
            "title": "Moment Image",
            "description": """
            The picture of a display recorded at a moment, as PNG: the whole display at its size in points, or an area of it with every pixel recorded. \
            Give an area to read small text, codes and digits. Give any link or a time.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "link": linkOrTime,
                    "displayID": ["type": "integer", "description": "The display, as moment gives it in screens; the display in use when not given."],
                    "area": [
                        "type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4,
                        "description": "x, y, width and height in points, as the frame of a window or of a display in moment.",
                    ],
                ],
                "required": ["link"],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
        [
            "name": "apps",
            "title": "Apps",
            "description": "The apps recorded in front, most recently used first, with the link and the last moment of each.",
            "inputSchema": ["type": "object", "properties": ["before": before, "skip": skip], "additionalProperties": false],
            "outputSchema": AgentAnswerForm.apps,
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
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Only people one of whose names or handles holds this."],
                    "before": before, "skip": skip,
                ],
                "additionalProperties": false,
            ],
            "outputSchema": AgentAnswerForm.people,
            "annotations": readOnly,
        ],
        [
            "name": "devices",
            "title": "Devices",
            "description": """
            The devices of which the library holds records: this Mac, and the user's other devices whose activity macOS reported \
            (the apps in front, what played, Focus, notifications, messages and calls). Each has its identifier and that identifier's scope, \
            the identifiers Apple's sync gave it (aliases), what the system says it is, the name the user gave it, and the period, count and apps of what is held and not of an excluded app. \
            A span or event that macOS reported names its device the same way, with its source.
            """,
            "inputSchema": ["type": "object", "additionalProperties": false],
            "outputSchema": AgentAnswerForm.devices,
            "annotations": readOnly,
        ],
    ]

    /// What an agent is told about the server before it calls a tool.
    func instructions() -> String {
        let zone = TimeZone.current
        return """
        This server reads what Computer History recorded on this Mac: the screen, the windows in front, the activity log, \
        and speech. It never changes anything. This Mac's time zone is \(zone.identifier) (\(Self.offset(of: zone))); \
        every time is ISO 8601. \
        Answers name moments, spans, passages and apps with links such as \(scheme)://moment/2026-01-31T09:30:00.000Z. \
        A link stays valid: keep it, give it to moment or moment_image later, or give it to the user, who can open it to see that moment. \
        An answer that would be too long is cut and says how to ask for the rest (cut, truncated, eventsCut, speechCut, statesCut). \
        Apps the user excluded from recording are left out of every answer. \
        Records of the user's other devices that macOS reported carry the device and its identifier (see devices). \
        A device whose identifierScope is account has the same identifier in the answers of every Mac of the account; \
        two Macs' answers also hold one device when an alias's syncIdentifier is the same in both.
        """
    }

    // MARK: Calls

    static let changedMeanwhile: [String: JSONValue] = [
        "content": [["type": "text", "text": "The excluded apps or the recordings changed. Ask again."]],
        "isError": true,
    ]

    /// What an answer may hold when it is made: the list of excluded apps, and the library's
    /// writes. It may not be sent once the list changed, or a write may hide something of it.
    struct Revision: Sendable {
        fileprivate let exclusions: Int
        fileprivate let records: Int
        /// The excluded apps the answer is made for.
        let apps: ExcludedApps
    }

    var revision: Revision {
        // The list first: an answer made for a list that changes after this is refused by it.
        let (exclusions, apps) = self.exclusions.snapshot
        return Revision(exclusions: exclusions, records: library.answerRevision.current, apps: apps)
    }

    /// Whether answers made at these revisions may still be sent.
    func holds(_ revisions: Revision...) -> Bool { ifCurrent(revisions) { true } ?? false }

    /// Does a transfer only while the revisions hold, and keeps them until the transfer is done.
    func ifCurrent<T: Sendable>(_ revision: Revision, _ transfer: () -> T) -> T? { ifCurrent([revision], transfer) }

    func ifCurrent<T: Sendable>(_ revisions: [Revision], _ transfer: () -> T) -> T? {
        exclusions.ifCurrent(revisions.map(\.exclusions)) {
            library.answerRevision.ifHolds(revisions.map { ($0.records, $0.apps) }) { transfer() }
        } ?? nil
    }

    /// The result of a call, as the protocol's `CallToolResult`.
    func call(_ name: String, arguments: [String: JSONValue]) async -> [String: JSONValue] {
        // The app's own work, so before the call reads as an agent, which may not write.
        if let date = Self.lastPictureDate(of: name, arguments, scheme: scheme) { await finishPictures(date) }
        // Check the result for direct callers too. The connection keeps its
        // own earlier revision until it has written the complete reply.
        let revision = revision
        let answer = await Library.$hiddenApps.withValue(revision.apps) {
            // A part at a time, before the call's statements need them. What fails here fails
            // again in the call, and is answered there.
            try? await library.gatherPermittedTimes()
            return await perform(name, arguments: arguments)
        }
        return holds(revision) ? answer : Self.changedMeanwhile
    }

    /// By when the pictures were taken that a call can give; `nil` when it gives none.
    private static func lastPictureDate(of name: String, _ arguments: [String: JSONValue], scheme: String) -> Date? {
        switch name {
        case "search":
            guard let period = try? period(arguments) as DateInterval?? else { return nil }
            return period?.end ?? .distantFuture
        case "timeline":
            guard arguments["include"]?.array?.contains("pictures") == true else { return nil }
            return (try? period(arguments) as DateInterval??)??.end
        case "moment", "moment_image":
            guard let link = try? link(arguments["link"], scheme: scheme) else { return nil }
            // What else a link names can have been on screen until now.
            return if case .moment(let date) = link { name == "moment" ? date.addingTimeInterval(reach(arguments)) : date } else { .distantFuture }
        default: return nil
        }
    }

    private func perform(_ name: String, arguments: [String: JSONValue]) async -> [String: JSONValue] {
        do {
            switch name {
            case "search": return Self.text(try await search(arguments))
            case "timeline": return Self.text(try await timeline(arguments))
            case "moment": return Self.text(try await moment(arguments))
            case "moment_image": return try await momentImage(arguments)
            case "apps": return Self.text(try await apps(arguments))
            case "people": return Self.text(try await listPeople(arguments))
            case "devices": return Self.text(try await devices())
            default: throw Refusal("Unknown tool: \(name)")
            }
        } catch let refusal as Refusal {
            return ["content": [["type": "text", "text": .string(refusal.message)]], "isError": true]
        } catch is Library.PermittedTextChanged {
            return Self.changedMeanwhile
        } catch {
            return ["content": [["type": "text", "text": .string("The library could not be read: \(error.localizedDescription)")]], "isError": true]
        }
    }

    /// An answer, both as text and as a value in the form its tool describes: some agents show
    /// their model only the one, some only the other.
    private static func text(_ value: JSONValue) -> [String: JSONValue] {
        [
            "content": [["type": "text", "text": .string(String(decoding: value.encoded(), as: UTF8.self))]],
            "structuredContent": value, "isError": false,
        ]
    }

    /// The items of a list, from the first, that take no more than `room` bytes together. The
    /// texts of a long one are shortened, so that it takes no more than its share, a quarter,
    /// and leaves room for others. One is always given, so that an agent that reads on gets further.
    /// - Parameter share: The part of the room that one item takes at most.
    private static func fitting(_ items: some Sequence<(item: JSONValue, rest: LongTexts.Rest)>, in room: Int, share: Int = 4) -> [JSONValue] {
        fitting(items.lazy.map { item, rest in LongTexts.shortened(item, toFit: room / share, rest: rest) }, in: room)
    }

    private static func fitting(_ items: some Sequence<JSONValue>, in room: Int) -> [JSONValue] {
        var length = 0
        var given: [JSONValue] = []
        for item in items {
            length += item.encoded().count + 1
            guard length <= room || given.isEmpty else { break }
            given.append(item)
        }
        return given
    }

    // MARK: search

    private func search(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let text = arguments["query"]?.string ?? ""
        var query = SearchQuery(text: text, isLimitedToMarked: arguments["markers"]?.bool ?? false)
        var namesNothing = false
        if let apps = arguments["apps"]?.array, !apps.isEmpty {
            query.bundleIDs = try await bundleIDs(of: apps.compactMap(\.string))
            namesNothing = query.bundleIDs.isEmpty
        }
        if let sites = arguments["sites"]?.array, !sites.isEmpty {
            query.hosts = Self.hosts(of: sites.compactMap(\.string))
        }
        if let people = arguments["people"]?.array, !people.isEmpty {
            query.people = try await searchPeople(of: people.compactMap(\.string))
        }
        query.period = try Self.period(arguments)
        // After the other arguments: an excluded app is refused and answered in every way as
        // one that was never recorded. A site that only it showed finds nothing, as one never visited.
        guard namesNothing || !query.isEmpty else { throw Refusal("Give a query, apps, sites, a period (from, to), people or markers.") }
        // Without the picture models nothing is found, and the pictures of the scope are not read.
        let pictureSearch = await pictureSearch?.canSearch == true ? pictureSearch : nil
        let chosen = try await library.queryForSearch(
            query, spelling: spelling, asTyped: arguments["asTyped"]?.bool ?? false, withPictures: pictureSearch != nil
        )
        var answer: [String: JSONValue] = ["results": []]
        if chosen.text != query.text {
            answer["correction"] = [
                "typed": Self.cut(query.text, to: 1_000), "added": Self.cut(chosen.text, to: 1_000),
                "reason": "One or more words were not found as typed, so the first results are for the added words.",
            ]
        }
        if namesNothing { return .object(answer) }
        let limit = Self.integer(arguments["limit"], default: 20, in: 1...100)
        // The panel's search, whatever the limit, so that an answer's first results are the panel's.
        let found = try await SearchResults.find(query, using: chosen, in: library, semanticIndex: semanticIndex, pictureSearch: pictureSearch)
        let ranked = try await found.reranked(by: reranker, in: library)
        let matches = ranked ?? found
        let candidates = matches.ordered
        let (kept, isCut, own, hashes, texts) = try await library.read { library in
            // One more than is given tells that there are more.
            let passed = try AgentGate().pass(candidates, limit: limit + 1, in: library)
            let (kept, isCut) = (Array(passed.prefix(limit)), passed.count > limit)
            let hashes = try library.passageHashes(identifiers: kept.compactMap(\.item.passageID))
            return (
                kept, isCut, kept.contains { $0.item.interaction != nil } ? try library.ownHandles() : [], hashes,
                Dictionary(uniqueKeysWithValues: try library.passages(identifiers: Array(hashes.keys)).map { ($0.id, $0.text) })
            )
        }
        // The gate may have left out a result, so its position cannot tell us which words found it.
        let added = matches.second == nil ? [] : Set(matches.first.results.map(\.id))
        let typedTerms = query.terms
        let addedTerms = chosen.terms
        let results = kept.map { passed -> JSONValue in
            let result = passed.item
            var item: [String: JSONValue] = ["time": .string(Self.format(result.date))]
            var passage: JSONValue?
            // An interaction of another device has no moment here.
            if result.frame != nil || result.interaction == nil { item["moment"] = link(.moment(of: result.date)) }
            if let frame = result.frame {
                item["app"] = .string(frame.appName)
                item["bundleID"] = .string(frame.bundleID)
                item["window"] = JSONValue(frame.windowTitle)
                item["url"] = JSONValue(frame.url)
                item["displayID"] = JSONValue(frame.displayID.map(Double.init))
            } else if let app = result.bundleID {
                // The moment was recorded without a picture, or its pictures are gone.
                item["bundleID"] = .string(app)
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
                let terms = added.contains(result.id) ? addedTerms : typedTerms
                var part: [String: JSONValue] = ["link": link(.passage(hash)), "text": Self.excerpt(text, holding: terms)]
                if text.count > Self.excerptLength {
                    let excerpt = part["text"]?.string ?? ""
                    let given = excerpt.count - (excerpt.hasPrefix("…") ? 1 : 0) - (excerpt.hasSuffix("…") ? 1 : 0)
                    part["cut"] = .string("About \(given) of the text's \(text.count) characters. For all of it, give this link to moment.")
                }
                passage = .object(part)
            }
            if case .speech = result.id {
                item["foundBy"] = "speech"
                if let app = result.playbackBundleID { item["playbackBundleID"] = .string(app) }
            } else if result.pictureBox != nil {
                item["foundBy"] = "picture"
            }
            if ranked != nil { item["judgedClose"] = .bool(result.isJudgedClose) }
            // The window is that of the picture, which can be earlier than the result.
            let source = result.frame.flatMap { result.interaction == nil ? $0 : nil }.map { LibraryLink.moment(of: $0.date).url(scheme: scheme).absoluteString } ?? Self.format(result.date)
            let place = "For all of it, give \(source) to moment."
            item = LongTexts.shortened(.object(item), toFit: Self.resultLimit, rest: .elsewhere(place)).object ?? item
            item["passage"] = passage
            return .object(item)
        }
        let correctionSize = answer["correction"]?.encoded().count ?? 0
        let given = Self.fitting(results, in: Self.listLimit - correctionSize)
        let count = given.count
        answer["results"] = .array(given)
        if count < results.count {
            answer["cut"] = .string("\(isCut ? "At least " : "")\(results.count - count) more results did not fit in this answer. Those given are the best; to see others, ask for a part of the period, or for fewer apps or sites.")
        } else if isCut {
            answer["cut"] = .string("There are more results than the limit of \(limit). Those given are the best; to see others, \(limit < 100 ? "give a higher limit, up to 100, or " : "")ask for a part of the period, or for fewer apps or sites.")
        }
        return .object(answer)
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
        let people = try await people.people()
        var found: [SearchPerson] = []
        for name in names {
            let matches = people.filter { $0.handles.contains { $0.handle.identifier.caseInsensitiveCompare(name) == .orderedSame } }
            guard !matches.isEmpty else { throw Refusal("No message or call with \(name.prefix(200)) was recorded. The people tool lists those that were.") }
            for person in matches.map({ SearchPerson(handles: Set($0.personHandles), name: $0.card?.name) }) where !found.contains(person) {
                found.append(person)
            }
        }
        return found
    }

    /// The bundle identifiers of apps given by name or by identifier. An app that was not
    /// recorded has none.
    private func bundleIDs(of names: [String]) async throws -> Set<String> {
        Set(try await library.applications().filter { app in
            names.contains { $0 == app.bundleID || app.name?.localizedCaseInsensitiveCompare($0) == .orderedSame }
        }.map(\.bundleID))
    }

    /// The hosts of sites given by host, by the site's name without "www.", or by a page's
    /// address: the site's name, with or without "www." before it. They are not looked up: a
    /// host that no permitted window showed finds nothing, in the same way as one that is
    /// recorded only under the other name.
    private static func hosts(of names: [String]) -> Set<String> {
        Set(names.flatMap { name in
            let site = SiteRecord.name(of: SiteRecord.host(of: name) ?? name.lowercased())
            return [site, "www." + site]
        })
    }

    // MARK: timeline

    /// How much of a period is read while the library is held, at most.
    private static let timelinePart: TimeInterval = 6 * 3_600

    private func timeline(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        guard let period = try Self.period(arguments), arguments["from"] != nil, arguments["to"] != nil else {
            throw Refusal("Give the period as from and to.")
        }
        return try await timeline(
            of: period, include: Set(arguments["include"]?.array?.compactMap(\.string) ?? ["windows", "notRecorded"]),
            limit: Self.integer(arguments["limit"], default: Self.timelineLimit, in: 1...2000), room: Self.listLimit
        )
    }

    private static let timelineLimit = 500

    private func timeline(of period: DateInterval, include: Set<String>, limit: Int, room: Int) async throws -> JSONValue {
        let gate = AgentGate()
        let devices = try await deviceRecords()
        // The period is read a part at a time, with the library free between two parts, and no
        // further than the limit.
        var items: [(date: Date, item: JSONValue, rest: LongTexts.Rest)] = []
        var start: Date? = period.start
        // An event or a picture whose time is written as the start of the period is of it.
        let first = period.start.addingTimeInterval(-LibraryLink.writtenPrecision)
        while let from = start, items.count <= limit {
            let (spans, speech, sounds, events, pictures, next) = try await library.read { library in
                // A part ends after so many hours, or so many records, whichever comes first: no
                // more than the answer can hold.
                let end = min(period.end, from.addingTimeInterval(Self.timelinePart), try library.endOfTimelinePart(after: from, size: min(Library.permittedPartSize / 8, limit + 1), withPictures: include.contains("pictures")) ?? .distantFuture)
                let wanted = try library.spans(from: from, to: end).compactMap { span -> (span: SpanRecord, window: WindowValue?)? in
                    // What began before this part was in an earlier one, or is in the first.
                    guard from == period.start || span.startDate > from else { return nil }
                    let window = span.kind == SpanRecord.windowKind ? try? JSONDecoder().decode(WindowValue.self, from: Data(span.value.utf8)) : nil
                    let isWanted = switch span.kind {
                    case SpanRecord.windowKind: include.contains("windows") && window?.isFront == true
                    case SpanRecord.unavailableKind: include.contains("notRecorded")
                    case SessionStateSource.screenLockedKind, SessionStateSource.asleepKind, SessionStateSource.displaysAsleepKind:
                        include.contains("notRecorded") || include.contains("states")
                    case SpanRecord.speechKind: include.contains("speech")
                    default: include.contains("states")
                    }
                    return isWanted ? (span, window) : nil
                }
                let events = !include.contains("events") ? [] : from == period.start
                    ? try library.typing(underWayAt: first) + library.events(from: first, to: end)
                    : try library.events(from: from, to: end).filter { $0.date > from }
                // Past a time of which nothing is held in one step.
                let activity = end < period.end ? try library.firstActivity(after: end, withPictures: include.contains("pictures")) : nil
                let next = activity.flatMap { $0 <= period.end ? max(end, $0.addingTimeInterval(-1)) : nil }
                // No span or event says that sound was recorded, so the time stepped over is asked for too.
                let sounds = include.contains("speech") ? try gate.sounds(from: from, to: next ?? period.end, in: library).filter {
                    $0.item.startDate <= next ?? period.end && $0.item.endDate ?? .distantFuture > from
                        && (from == period.start || $0.item.startDate > from)
                } : []
                let pictures = include.contains("pictures") ? try gate.pictures(from: from == period.start ? first : from, to: end, in: library).filter { from == period.start || $0.item.frame.date > from } : []
                let speech = try gate.pass(library.speech(of: wanted.map(\.span).filter { $0.kind == SpanRecord.speechKind }), of: \.span, in: library)
                return (
                    try gate.pass(wanted.filter { $0.span.kind != SpanRecord.speechKind }, of: \.span, in: library), speech, sounds, gate.pass(events), pictures, next
                )
            }
            var found = spans.map { (date: $0.item.span.startDate, item: describe($0.part(\.span), window: $0.item.window, devices: devices), rest: LongTexts.Rest.link) }
            // Its passages are one text here and stand apart in the answer of `moment`.
            let speechRest = LongTexts.Rest.elsewhere("For all of it, give this link to moment and read speech.")
            found += speech.map { ($0.item.span.startDate, describe($0, devices: devices) { .string($0.passages.map(\.text).joined(separator: "\n")) }, speechRest) }
            found += sounds.map { ($0.item.startDate, Self.describe($0), .nowhere) }
            found += events.map { ($0.item.date, Self.describe($0, devices: devices), .time) }
            found += pictures.map { ($0.item.frame.date, describe($0), .picture) }
            items += found.sorted { $0.date < $1.date }
            start = next
            if start != nil { try await Library.pauseBetweenParts() }
        }
        var answer: [String: JSONValue] = [
            "from": .string(Self.format(period.start)), "to": .string(Self.format(period.end)),
        ]
        let asked = items.prefix(limit).map { (item: $0.item, rest: $0.rest) }
        var share = 4
        var given = Self.fitting(asked, in: room, share: share)
        // Long ones that all began by the start of the period would come again at each asking:
        // they are shortened further, until one that is later is reached.
        while given.count < asked.count, items[given.count].date <= period.start, share < 256 {
            share *= 4
            given = Self.fitting(asked, in: room, share: share)
        }
        let count = given.count
        answer["items"] = .array(given)
        if items.count > count {
            let next = Self.format(max(items[count].date, period.start))
            // More than fits is not given for a higher limit.
            let other = count == limit ? ", or with a higher limit" : ""
            answer["truncated"] = .string("There are more items, the next at \(next): ask timeline again with from at that time\(other). Items of that time and those that still held then come again.")
        }
        return .object(answer)
    }

    // MARK: moment

    /// The same whatever the reason, so that it does not say that something was left out.
    private static let noPicture = "No picture of the screen is held for this moment."

    /// The same whatever the reason, as for a picture.
    static let noWindowText = "No text from the app itself is held for the window in front at this moment. What its picture shows is in screens."

    private func moment(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let link = try Self.link(arguments["link"], scheme: scheme)
        let reach = Self.reach(arguments)
        let skipped = Self.integer(arguments["textFrom"], default: 0, in: 0...10_000_000)
        let gate = AgentGate()
        let devices = try await deviceRecords()
        var answer: [String: JSONValue] = [:]
        let target = try await target(of: link, gate)
        let date = target.date
        let moment = try await library.read { library in try gate.moment(at: date, reach: reach, in: library) }
        // The screen keeps its own link. A still can predate the text that led here.
        if case .moment(let asked) = link {
            answer["moment"] = self.link(link)
            answer["time"] = .string(Self.format(asked))
        } else {
            answer["moment"] = self.link(.moment(of: date))
            answer["time"] = .string(Self.format(date))
        }
        if moment.pictures.isEmpty { answer["screensNote"] = .string(Self.noPicture) }
        answer["sounds"] = .array(moment.sounds.map(Self.describe))
        answer["markers"] = .array(moment.markers.map { .string(Self.format($0)) })
        // What the link names, then the moment it goes to. A long text in any of them is read
        // on from where it was cut, as those of the screen are.
        var whole: [String: [JSONValue]] = [:]
        if let passed = target.span {
            let span = passed.item
            let window = span.kind == SpanRecord.windowKind ? try? JSONDecoder().decode(WindowValue.self, from: Data(span.value.utf8)) : nil
            whole["span"] = [describe(passed, window: window, devices: devices)]
        }
        if let passage = target.passage {
            var item: [String: JSONValue] = ["link": self.link(link), "text": .string(passage.text)]
            item["first"] = JSONValue(passage.firstDate.map(Self.format))
            item["last"] = JSONValue(passage.lastDate.map(Self.format))
            whole["passage"] = [.object(item)]
        }
        whole["windows"] = moment.windows.map {
            var item = describe($0.part(\.span), window: $0.item.value, devices: devices).object ?? [:]
            if let name = moment.displays.name(of: $0.item.value) { item["display"] = .string(name) }
            return .object(item)
        }
        // One near the moment is told of too: that it was over, or had not begun, is said.
        func distance(_ span: SpanRecord) -> TimeInterval {
            max(0, span.startDate.addingTimeInterval(-span.resolution).timeIntervalSince(date), span.endDate.map { date.timeIntervalSince($0.addingTimeInterval(span.resolution)) } ?? 0)
        }
        // A state does not hold at its end any more.
        func isBeside(_ span: SpanRecord) -> Bool {
            distance(span) > 0 || span.resolution == 0 && span.endDate.map { $0 <= date } == true
        }
        whole["states"] = moment.states.filter { !isBeside($0.item) }.map { describe($0, window: nil, devices: devices) }
        let beside = moment.states.filter { isBeside($0.item) }.map { passed in
            var item = describe(passed, window: nil, devices: devices).object ?? [:]
            item["held"] = false
            return Near(date: passed.item.startDate, distance: distance(passed.item), item: .object(item), rest: .link)
        }
        let speech = moment.speech.map { passed -> Near in
            // What the link names comes before what else was said then.
            let span = passed.item.span
            let away = span.uuid == target.span?.item.uuid ? -1 : distance(span)
            let length = passed.item.text.passages.reduce(0) { $0 + $1.text.count }
            return Near(date: span.startDate, distance: away, length: length) { part in
                describe(passed, devices: devices) { Self.text(of: $0, in: part, readingOn: "give the link of this sentence to moment") }
            }
        }
        let events = moment.events.map {
            Near(date: $0.item.date, distance: abs($0.item.date.timeIntervalSince(date)), item: Self.describe($0, devices: devices), rest: .time)
        }
        let readings = moment.pictures.map { passed -> TextReading? in
            let size = CGSize(width: passed.item.pixelWidth, height: passed.item.pixelHeight)
            return passed.item.text.map { reading in FrameContent(reading)?.inReadingOrder(size: size).reading ?? reading }
        }
        // The texts share the room that is left: the shorter ones are whole, the longer ones cut
        // alike. When little is left for them, less is told of what was near the moment.
        for part in [1, 2, 4] {
            let nearStates = Self.nearest(beside, in: Self.nearStatesLimit / part, isAt: { _ in false })
            let nearSpeech = Self.nearest(speech, in: Self.speechLimit / part, readFrom: skipped)
            let nearEvents = Self.nearest(events, in: Self.eventsLimit / part, readFrom: skipped)
            answer["statesCut"] = nearStates.left == 0 ? nil : .string("\(nearStates.left) more states that held near the moment and not at it did not fit in this answer: ask timeline for them, with include states.")
            answer["speechCut"] = nearSpeech.left == 0 ? nil : .string("\(nearSpeech.left) more sentences, further from the moment, did not fit in this answer: ask timeline for them, with include speech.")
            answer["eventsCut"] = nearEvents.left == 0 ? nil : .string("\(nearEvents.left) more events, further from the moment, did not fit in this answer: ask timeline for them, with include events.")
            answer["around"] = try await timeline(
                of: DateInterval(start: date.addingTimeInterval(-reach), end: date.addingTimeInterval(reach)),
                include: ["windows", "notRecorded", "pictures"], limit: Self.timelineLimit, room: Self.aroundLimit / part
            )
            let room = Self.answerLimit - JSONValue.object(answer).encoded().count
            var budget = Self.textBudget
            while true {
                var texts = texts(of: moment, readings: readings, part: skipped..<(skipped + budget))
                func shortened(_ name: String) -> [JSONValue] {
                    (whole[name] ?? []).map { LongTexts.shortened($0, from: skipped, to: budget, rest: .link) }
                }
                texts["span"] = shortened("span").first
                texts["passage"] = shortened("passage").first
                texts["windows"] = .array(shortened("windows"))
                texts["states"] = .array(shortened("states") + nearStates.items(from: skipped, to: budget))
                texts["speech"] = .array(nearSpeech.items(from: skipped, to: budget))
                texts["events"] = .array(nearEvents.items(from: skipped, to: budget))
                if JSONValue.object(texts).encoded().count <= room { return .object(answer.merging(texts) { $1 }) }
                // The last time round, however little is left of each text.
                let least = part == 4 ? Self.leastTextBudget / 100 : Self.leastTextBudget
                if budget <= least {
                    if part == 4 { return .object(answer.merging(texts) { $1 }) }
                    break
                }
                budget = max(least, budget * 3 / 4)
            }
        }
        return .object(answer)
    }

    /// A record of something at or near a moment.
    private struct Near {
        let date: Date
        /// How far from the moment, in seconds: 0 at the moment.
        let distance: TimeInterval
        /// How long its longest text is.
        let length: Int
        /// The record with this part of its long texts.
        let part: (Range<Int>) -> JSONValue

        init(date: Date, distance: TimeInterval, length: Int, part: @escaping (Range<Int>) -> JSONValue) {
            self.date = date
            self.distance = distance
            self.length = length
            self.part = part
        }

        init(date: Date, distance: TimeInterval, item: JSONValue, rest: LongTexts.Rest) {
            self.init(date: date, distance: distance, length: LongTexts.longest(in: item)) {
                LongTexts.shortened(item, from: $0.lowerBound, to: $0.count, rest: rest)
            }
        }
    }

    /// The records nearest to a moment.
    private struct Nearest {
        /// Those at the moment, whose texts share the room of the answer, by their place in the order of time.
        let whole: [(place: Int, record: Near)]
        /// Those near it, each shortened to its share of the room of their list.
        let near: [(place: Int, item: JSONValue)]
        /// How many did not fit.
        let left: Int

        /// The records in order of time, with a part of each text of those at the moment.
        func items(from start: Int, to limit: Int) -> [JSONValue] {
            (whole.map { (place: $0.place, item: $0.record.part(start..<(start + limit))) } + near).sorted { $0.place < $1.place }.map(\.item)
        }
    }

    /// The records nearest to a moment, as many as fit in `room`.
    /// - Parameters:
    ///   - start: Where in the long texts the answer begins.
    ///   - isAt: Whether a record is at the moment itself. Such records are not counted in the
    ///     room: a few of them, and when a text is read on every one that goes on there, since
    ///     records of one time are not told apart by it.
    private static func nearest(
        _ records: [Near], in room: Int, readFrom start: Int = 0,
        // The time an agent gives is one as an answer wrote it: up to a millisecond later (`format`).
        isAt: (Near) -> Bool = { $0.distance <= 0.001 }
    ) -> Nearest {
        let placed = records.enumerated().sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }.enumerated()
            .map { (place: $0.offset, record: $0.element.element) }
        let sorted = placed.sorted { ($0.record.distance, $0.place) < ($1.record.distance, $1.place) }
        let at = sorted.filter { isAt($0.record) }
        let goingOn = start == 0 ? [] : at.filter { $0.record.length > start }
        let whole = goingOn.isEmpty ? Array(at.prefix(4)) : goingOn
        let places = Set(whole.map(\.place))
        let others = sorted.filter { !places.contains($0.place) }
        let given = fitting(others.lazy.map { LongTexts.fitted(to: room / 4, $0.record.part) }, in: room)
        return Nearest(whole: whole, near: zip(others, given).map { ($0.place, $1) }, left: others.count - given.count)
    }

    /// The least of a text that is given, also when what is around it fills an answer.
    private static let leastTextBudget = 1_000

    /// What an answer about a moment holds of its pictures and of the window's own text, with
    /// one part of each text, in characters.
    private func texts(
        of moment: AgentGate.PassedMoment, readings: [TextReading?], part: Range<Int>
    ) -> [String: JSONValue] {
        var answer: [String: JSONValue] = [
            "screens": .array(zip(moment.pictures, readings).map { describe($0.item, reading: $1, on: moment.displays, part: part) }),
        ]
        if let windowText = moment.windowText?.item {
            var text = Self.text(of: windowText.text, in: part).object ?? [:]
            text["source"] = "app"
            text["bundleID"] = JSONValue((try? JSONDecoder().decode(WindowContentValue.self, from: Data(windowText.span.value.utf8)))?.bundleID)
            text["start"] = .string(Self.format(windowText.span.startDate))
            text["end"] = JSONValue(windowText.span.endDate.map(Self.format))
            if windowText.span.resolution > 0 { text["within"] = .number(windowText.span.resolution) }
            if windowText.isTruncated { text["readUntil"] = "The app's text was read up to a limit; there was more." }
            answer["windowText"] = .object(text)
        } else if moment.windows.contains(where: \.item.value.isFront) {
            answer["windowTextNote"] = .string(Self.noWindowText)
        }
        return answer
    }

    /// How far before and after a moment to tell of, in seconds.
    private static func reach(_ arguments: [String: JSONValue]) -> TimeInterval {
        TimeInterval(integer(arguments["around"], default: 30, in: 1...900))
    }

    /// One display's picture, with the window it shows in front and the text read in it.
    private func describe(
        _ frame: MomentRecord.Frame, reading: TextReading?, on displays: ConnectedDisplays, part: Range<Int>
    ) -> JSONValue {
        var shown: [String: JSONValue] = [
            "moment": link(.moment(of: frame.reference.date)), "time": .string(Self.format(frame.reference.date)),
            "displayID": .number(Double(frame.displayID)),
        ]
        shown["display"] = JSONValue(displays.name(of: frame))
        shown["frame"] = displays.bounds(of: frame).map(Self.rectangle)
        if !frame.reference.bundleID.isEmpty || !frame.reference.appName.isEmpty {
            shown["app"] = .string(frame.reference.appName)
            shown["bundleID"] = .string(frame.reference.bundleID)
        }
        shown["window"] = JSONValue(frame.reference.windowTitle)
        shown["url"] = JSONValue(frame.reference.url)
        shown = LongTexts.shortened(.object(shown), from: part.lowerBound, to: part.count, rest: .picture).object ?? shown
        // A frame that waits to be read again keeps the text it was read with before.
        switch frame.textState {
        case _ where frame.text != nil, .read:
            let text = Self.text(of: reading, in: part)
            var details: [String: JSONValue] = ["source": "picture", "note": .string(Self.pictureNote)]
            if frame.textState != .read { details["reading"] = "From an earlier reading: the picture waits to be read again." }
            shown["text"] = text.object.map { .object($0.merging(details) { $1 }) } ?? text
        case .notRead, .unfinished: shown["text"] = "Not read yet."
        case .unreadable: shown["text"] = "Could not be read."
        }
        return .object(shown.filter { $0.value != .null })
    }

    /// The moment a link goes to, with the span or the passage it names. The walk for a
    /// window in front lets the library go between its parts.
    private func target(of link: LibraryLink, _ gate: AgentGate) async throws -> (date: Date, span: AgentGate.Passed<SpanRecord>?, passage: PassageRecord?) {
        var span: AgentGate.Passed<SpanRecord>?
        switch link {
        case .span(let uuid):
            span = try await library.read { library in
                guard let found = try library.span(uuid: uuid), let passed = try gate.pass([found], in: library).first else { throw Refusal.gone }
                return passed
            }
        case .passage(let hash):
            guard let passage = try await library.passage(hash: hash), let last = passage.lastDate else { throw Refusal.gone }
            return (last, nil, passage)
        case .moment(let asked):
            // The time may be that of a picture as written (`Library.date(of:)`). One that is
            // not given does not say so by moving the time.
            let picture = try await library.read { library in
                try gate.pictures(from: asked.addingTimeInterval(-LibraryLink.writtenPrecision), to: asked, in: library).last
            }
            return (picture?.item.frame.date ?? asked, nil, nil)
        case .app, .site, .page, .file:
            break
        }
        guard let date = try await library.date(of: link) else { throw Refusal.gone }
        return (date, span, nil)
    }

    private func momentImage(_ arguments: [String: JSONValue]) async throws -> [String: JSONValue] {
        let link = try Self.link(arguments["link"], scheme: scheme)
        let gate = AgentGate()
        // The picture is the one `moment` describes at this time.
        let date = try await target(of: link, gate).date
        let moment = try await library.read { library in try gate.moment(at: date, reach: 0, in: library) }
        let display = arguments["displayID"]?.number
        guard let picture = moment.pictures.first(where: { display == nil || Double($0.item.displayID) == display })?.item else {
            throw Refusal(Self.noPicture)
        }
        let frame = picture.reference
        let area = try Self.area(arguments["area"])
        // The checks above are of this frame alone, so no other picture of its movie may stand in for it.
        guard var image = try? await imageProvider.image(for: frame, requireExactSample: true) else { throw Refusal("The picture could not be made.") }
        if let area {
            guard let bounds = moment.displays.bounds(of: picture) else { throw Refusal("Where this display was is not known, so no area of it can be given.") }
            guard let part = Self.pixels(of: area, in: bounds, width: image.width, height: image.height), let cropped = image.cropping(to: part) else {
                throw Refusal("The area is not on this display, which is at \(String(decoding: Self.rectangle(bounds).encoded(), as: UTF8.self)).")
            }
            image = cropped
        }
        guard let png = Self.png(of: image, scale: area == nil ? frame.scale ?? 1 : 1) else { throw Refusal("The picture could not be made.") }
        let caption: JSONValue = [
            "moment": self.link(.moment(of: frame.date)), "time": .string(Self.format(frame.date)),
            "app": .string(frame.appName), "window": JSONValue(frame.windowTitle), "displayID": JSONValue(frame.displayID.map(Double.init)),
        ]
        let title = LongTexts.shortened(caption, toFit: Self.resultLimit, rest: .picture)
        return [
            "content": [
                ["type": "image", "data": .string(png.base64EncodedString()), "mimeType": "image/png"],
                ["type": "text", "text": .string(String(decoding: title.encoded(), as: UTF8.self))],
            ],
            "isError": false,
        ]
    }

    // MARK: apps

    /// A list with the latest first, as much of it as an answer holds. What is left out is read
    /// on from the time of its first item.
    /// Many can have the same time, as the people of a group have that of its last message, so
    /// the place among them is said too.
    private static func list(_ name: String, _ items: [JSONValue], skipping arguments: [String: JSONValue], rest: LongTexts.Rest) -> JSONValue {
        let skipped = integer(arguments["skip"], default: 0, in: 0...1_000_000)
        let items = Array(items.dropFirst(skipped))
        let given = fitting(items.map { (item: $0, rest: rest) }, in: listLimit)
        let count = given.count
        var answer: [String: JSONValue] = [name: .array(given)]
        if count < items.count {
            let next = items[count]["last"]?.string.map { last in
                let same = given.count { $0["last"]?.string == last }
                // Those skipped before were of this time too when all of these are.
                let past = same == given.count ? skipped + same : same
                return "ask again with before \(last)" + (past > 0 ? " and skip \(past)" : "")
            } ?? "none of them has a time"
            answer["cut"] = .string("\(items.count - count) more did not fit in this answer: \(next).")
        }
        return .object(answer)
    }

    /// Whether something last seen at a date is asked for: no later than `before`.
    private static func isAsked(_ last: Date?, before: Date?) -> Bool {
        guard let before else { return true }
        // The time can be that of an item as written, which is up to a millisecond later.
        return last.map { $0 <= before } ?? true
    }

    private func apps(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let before = try Self.date("before", in: arguments)
        var apps: [JSONValue] = []
        for app in try await library.applications() where !app.bundleID.isEmpty {
            let last = try await library.date(of: .app(bundleID: app.bundleID))
            guard Self.isAsked(last, before: before) else { continue }
            apps.append(.object([
                "app": .string(app.name ?? app.bundleID), "bundleID": .string(app.bundleID), "link": link(.app(bundleID: app.bundleID)),
                "last": JSONValue(last.map(Self.format)),
            ].filter { $0.value != .null }))
        }
        // An app's last moment has its name in its window.
        return Self.list("apps", apps, skipping: arguments, rest: .link)
    }

    // MARK: people

    private func listPeople(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let before = try Self.date("before", in: arguments)
        let name = arguments["name"]?.string?.trimmingCharacters(in: .whitespaces) ?? ""
        let people = try await people.people().filter { person in
            guard Self.isAsked(person.lastDate, before: before) else { return false }
            let names = [person.name, person.card?.name] + person.handles.flatMap { [$0.name, $0.handle.identifier] }
            return name.isEmpty || names.contains { $0?.localizedStandardContains(name) == true }
        }
        return Self.list("people", people.map { person in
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
        }, skipping: arguments, rest: .nowhere)
    }

    // MARK: devices

    private func devices() async throws -> JSONValue {
        let reported = Dictionary(uniqueKeysWithValues: try await library.reportedDevices().map { ($0.device.id, $0) })
        let devices = try await library.devices()
        return ["devices": .array(devices.map { device in
            var item = Self.describe(device).object ?? [:]
            if let reported = reported[device.id] {
                item["first"] = .string(Self.format(reported.interval.start))
                item["last"] = .string(Self.format(reported.interval.end))
                item["reportedRecords"] = .number(Double(reported.recordCount))
                item["apps"] = .array(reported.applications.map { .string($0) })
            }
            return LongTexts.shortened(.object(item), toFit: Self.listLimit / max(4, devices.count), rest: .nowhere)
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

    private func describe(_ passed: AgentGate.Passed<SpanRecord>, window: WindowValue?, devices: [Int64: DeviceRecord]) -> JSONValue {
        let span = passed.item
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
            item["displayID"] = .number(Double(window.displayID))
            if let others = window.otherDisplayIDs { item["otherDisplayIDs"] = .array(others.map { .number(Double($0)) }) }
            item["frame"] = window.bounds.map(Self.rectangle)
        } else {
            item["identifier"] = JSONValue(Self.identifier(span.identifier, ofKind: span.kind))
            if var value = (try? JSONDecoder().decode(JSONValue.self, from: Data(span.value.utf8)))?.object {
                // The rows of the text and of the sound are numbers of this library alone, and
                // count the rows that are not given.
                value["reading"] = nil
                value["sound"] = nil
                if !value.isEmpty { item["value"] = .object(value) }
            }
        }
        // An end of null says the span still holds; other empty fields are left out.
        return .object(item.filter { $0.value != .null || $0.key == "end" })
    }

    private func describe(
        _ speech: AgentGate.Passed<MomentRecord.Speech>, devices: [Int64: DeviceRecord], text: (TextReading) -> JSONValue
    ) -> JSONValue {
        var item = describe(speech.part(\.span), window: nil, devices: devices).object ?? [:]
        item["text"] = text(speech.item.text)
        return .object(item)
    }

    private static func describe(_ passed: AgentGate.Passed<SoundStretch>) -> JSONValue {
        let sound = passed.item
        var item: [String: JSONValue] = [
            "kind": "sound", "track": .string(sound.track.kind), "start": .string(format(sound.startDate)), "end": JSONValue(sound.endDate.map(format)),
            "transcribed": .bool(sound.textState == .read),
        ]
        item["bundleID"] = JSONValue(sound.track.bundleID)
        switch sound.textState {
        case .read: break
        case .notRead, .unfinished: item["reason"] = "Not transcribed yet."
        case .unreadable: item["reason"] = "Could not be transcribed."
        }
        return .object(item.filter { $0.value != .null || $0.key == "end" })
    }

    /// A picture in a list: when it was taken, of which display, and the window in front there.
    private func describe(_ passed: AgentGate.Passed<(frame: FrameReference, displays: ConnectedDisplays)>) -> JSONValue {
        let (frame, displays) = passed.item
        var item: [String: JSONValue] = ["kind": "picture", "time": .string(Self.format(frame.date)), "moment": link(.moment(of: frame.date))]
        if let display = frame.displayID {
            item["displayID"] = .number(Double(display))
            item["display"] = JSONValue(displays.name(ofDisplay: display))
        }
        if !frame.bundleID.isEmpty { item["bundleID"] = .string(frame.bundleID) }
        if !frame.appName.isEmpty { item["app"] = .string(frame.appName) }
        item["window"] = JSONValue(frame.windowTitle)
        return .object(item.filter { $0.value != .null })
    }

    /// What a record says it is about. A message or a call has none to give: its identifier
    /// is the library's own, by which reports of it from several devices are told apart, and
    /// can hold the time it began.
    private static func identifier(_ identifier: String?, ofKind kind: String) -> String? {
        kind == SpanRecord.interactionKind ? nil : identifier
    }

    private static func describe(_ passed: AgentGate.Passed<EventRecord>, devices: [Int64: DeviceRecord]) -> JSONValue {
        let event = passed.item
        var item: [String: JSONValue] = ["kind": .string(event.kind), "time": .string(format(event.date))]
        if event.isImported {
            item["source"] = .string(event.source)
            item["device"] = devices[event.deviceID].map(describe) ?? .null
        }
        item["identifier"] = JSONValue(identifier(event.identifier, ofKind: event.kind))
        if let value = try? JSONDecoder().decode(JSONValue.self, from: Data(event.value.utf8)), value != [:] { item["value"] = value }
        return .object(item.filter { $0.value != .null })
    }

    /// A reading's passages, each with its part, cut to the budget all together.
    /// - Parameters:
    ///   - part: Which characters of the passages to give: an answer that was cut is read on
    ///     from where it ended.
    ///   - way: How to ask for the rest.
    private static func text(of reading: TextReading?, in part: Range<Int>, readingOn way: String = "ask again") -> JSONValue {
        guard let reading, !reading.passages.isEmpty else { return "No text was found." }
        let count = reading.passages.reduce(0) { $0 + $1.text.count }
        // A text that ends before the place asked for is given from its start.
        let given = LongTexts.part(of: count, from: part.lowerBound, to: part.count)
        var passages: [JSONValue] = []
        var position = 0
        for passage in reading.passages {
            let start = position
            position += passage.text.count
            guard position > given.lowerBound, start < given.upperBound else { continue }
            let rest = String(passage.text.dropFirst(max(0, given.lowerBound - start)))
            passages.append(["part": .string(name(of: passage.part)), "text": cut(rest, to: given.upperBound - max(start, given.lowerBound))])
        }
        var answer: [String: JSONValue] = ["passages": .array(passages)]
        if given.upperBound < count {
            answer["cut"] = .string("Characters \(given.lowerBound + 1) to \(given.upperBound) of \(count). The text goes on: \(way) with textFrom \(given.upperBound).")
        } else if given.lowerBound > 0 {
            answer["cut"] = .string("Characters \(given.lowerBound + 1) to \(count) of \(count): the end of the text.")
        }
        return .object(answer)
    }

    /// The part of a passage that a list of results shows: its start, or, when the first word
    /// looked for comes after that, the part around the word.
    static func excerpt(_ text: String, holding terms: [String]) -> JSONValue {
        guard text.count > excerptLength else { return .string(text) }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard let first = WordIndex.lines(holdingAnyOf: terms, among: words.map(String.init)).min(),
              text.distance(from: text.startIndex, to: words[first].endIndex) > excerptLength else { return cut(text, to: excerptLength) }
        var start = first
        while start > 0, text.distance(from: words[start - 1].startIndex, to: words[first].startIndex) <= excerptLength / 4 { start -= 1 }
        guard case .string(let part) = cut(String(text[words[start].startIndex...]), to: excerptLength) else { return .null }
        return .string("…" + part)
    }

    private static func rectangle(_ frame: CGRect) -> JSONValue {
        .array([frame.minX, frame.minY, frame.width, frame.height].map { .number(Double($0)) })
    }

    /// The part of a picture asked for, in its pixels, from a rectangle in the coordinates
    /// that windows and displays are given in.
    static func pixels(of area: CGRect, in display: CGRect, width: Int, height: Int) -> CGRect? {
        guard display.width > 0, display.height > 0 else { return nil }
        let across = Double(width) / display.width, down = Double(height) / display.height
        let part = CGRect(
            x: (area.minX - display.minX) * across, y: (area.minY - display.minY) * down, width: area.width * across, height: area.height * down
        ).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        return part.isEmpty ? nil : part
    }

    private static func area(_ value: JSONValue?) throws -> CGRect? {
        guard let value, value != .null else { return nil }
        let numbers = (value.array ?? []).compactMap(\.number)
        guard numbers.count == 4, numbers.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }), numbers[2] > 0, numbers[3] > 0 else {
            throw Refusal("Give area as four numbers: x, y, width and height.")
        }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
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

    // MARK: Arguments

    private static func link(_ value: JSONValue?, scheme: String) throws -> LibraryLink {
        guard let text = value?.string?.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
            throw Refusal("Give a link from another answer, or a time in ISO 8601.")
        }
        if let url = URL(string: text), let link = LibraryLink(url: url, scheme: scheme) { return link }
        if let date = LibraryLink.date(from: text) { return .moment(date) }
        throw Refusal("\(text.prefix(200)) is neither a link of this library (\(scheme)://…) nor a time in ISO 8601.")
    }

    private static func date(_ key: String, in arguments: [String: JSONValue]) throws -> Date? {
        guard let value = arguments[key] else { return nil }
        guard let text = value.string, let date = LibraryLink.date(from: text) else {
            throw Refusal("\(key) is not a time in ISO 8601, such as 2026-12-10T14:03:00.")
        }
        return date
    }

    private static func period(_ arguments: [String: JSONValue]) throws -> DateInterval? {
        let start = try date("from", in: arguments)
        let end = try date("to", in: arguments)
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

    /// A time in ISO 8601 in this Mac's time zone, to the millisecond, rounded up as links
    /// write it: at the time written, what it is the time of has been taken or has begun.
    static func format(_ date: Date) -> String {
        // `Date` holds no time of today more exactly than to a fraction of a microsecond.
        let date = Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000 - 0.001).rounded(.up) / 1000)
        return formatted(date)
    }

    private static func formatted(_ date: Date) -> String {
        formatter.withLock { kept in
            // Making a formatter takes longer than many dates; one is kept for the time zone.
            let zone = TimeZone.current
            if kept?.timeZone != zone {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                formatter.timeZone = zone
                kept = formatter
            }
            return kept!.string(from: date)
        }
    }

    private static let formatter = Mutex<ISO8601DateFormatter?>(nil)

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
