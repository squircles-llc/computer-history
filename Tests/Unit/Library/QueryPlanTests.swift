import Foundation
import Testing
@testable import App

/// The plans SQLite chooses for the statements the app runs most: listing apps and sites, the
/// timeline and a moment, searches, the agent tools, and the deletion runner. They run on a
/// library migrated through every entry, without statistics, as the app's library is. An
/// index that a later migration adds can take over a statement it was not made for; these
/// tests find that.
@Suite(.temporaryFolder, .timeLimit(.minutes(2))) struct QueryPlanTests {
    private static let apps = ["com.example.editor", "com.example.browser", "com.example.call"]

    /// A library with a little of every kind the statements read, so that each path runs.
    private func makeWorld() async throws -> RetentionWorld {
        let world = try await RetentionWorld()
        await world.library.forgetPreparedStatements()
        var frame: Int64 = 0
        for (index, app) in Self.apps.enumerated() {
            let start = Double(index) * 100
            let window = try await world.library.insert(SpanRecord(
                kind: SpanRecord.windowKind, deviceID: world.device, startDate: world.at(start), endDate: world.at(start + 60), resolution: 0, identifier: nil,
                value: StateReading.encoded(WindowValue(
                    bundleID: app, applicationName: app, title: "Window \(index)", url: "https://example\(index).org/page", displayID: 1, frame: nil, isFront: true
                )), source: "test"
            ))
            var frames: [RetentionWorld.Frame] = []
            for second in stride(from: 0.0, to: 60, by: 20) {
                frame += 1
                frames.append(.init(id: frame, seconds: start + second, gray: 40 + Int(second), window: window, text: "quokka\(index) numbat"))
            }
            try await world.recordMovie(id: Int64(index + 1), frames)
            _ = try await world.recordWindowContent("wombat\(index)", from: start, to: start + 30)
            _ = try await world.library.insert(SpanRecord(
                kind: AudioStateSource.inputUseKind, deviceID: world.device, startDate: world.at(start + 5), endDate: world.at(start + 15), resolution: 1,
                identifier: "1", value: #"{"bundleID":"\#(app)"}"#, source: "test"
            ))
            try await world.recordTyping("typed\(index)", at: start + 10, for: 2)
        }
        // The microphone heard the call while it used the microphone, so that deleting the call
        // cuts the sound (`microphoneCuts`).
        let sound = try await world.recordSound(.microphone, from: 200, for: 30)
        try await world.recordSpeech("spoken words", from: 202, to: 206, in: sound)
        try await world.library.indexWords()
        try await world.library.commit()
        return world
    }

    private func tools(_ library: Library) -> AgentTools {
        let exclusions = AgentExclusions()
        exclusions.set([Self.apps[2]])
        return AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links"
        )
    }

    /// Runs what the app runs most, on the library's own connection.
    private func exercise(_ world: RetentionWorld) async throws {
        let library = world.library
        _ = try await library.applications()
        _ = try await library.sites()
        _ = try await library.spans(from: world.at(0), to: world.at(400))
        _ = try await library.moment(at: world.at(30))
        _ = try await library.date(of: .site(host: "example1.org"))
        _ = try await library.date(of: .app(bundleID: Self.apps[0]))
        let since = world.at(-100), through = world.at(400)
        _ = try await library.read { try TimelineLayout.load(from: $0, since: since, through: through, extending: nil) }
        for query in [
            SearchQuery(text: "quokka0"), SearchQuery(text: "numbat", bundleIDs: [Self.apps[0]]), SearchQuery(text: "numbat", hosts: ["example1.org"]),
            SearchQuery(text: "spoken"), SearchQuery(period: DateInterval(start: world.at(0), end: world.at(200))),
        ] {
            _ = try await library.search(query)
        }
        let agent = tools(library)
        let from = AgentTools.format(world.at(-10)), to = AgentTools.format(world.at(400))
        for (name, arguments) in [
            ("apps", [:]), ("devices", [:]), ("people", [:]),
            ("search", ["query": JSONValue.string("numbat")]), ("search", ["query": .string("numbat"), "apps": .array([.string(Self.apps[1])])]),
            ("search", ["query": .string("numbat"), "sites": .array([.string("example1.org")])]),
            ("timeline", ["from": .string(from), "to": .string(to), "include": .array(["windows", "notRecorded", "speech", "states", "events", "pictures"].map(JSONValue.string))]),
            ("moment", ["link": .string(LibraryLink.moment(world.at(30)).url(scheme: "test-links").absoluteString)]),
            ("moment", ["link": .string(LibraryLink.site(host: "example1.org").url(scheme: "test-links").absoluteString)]),
            ("moment", ["link": .string(LibraryLink.app(bundleID: Self.apps[0]).url(scheme: "test-links").absoluteString)]),
        ] as [(String, [String: JSONValue])] {
            _ = await agent.call(name, arguments: arguments)
        }
        let excluded = ExcludedApps([Self.apps[2]])
        _ = try await library.excludedSoundUse(excluded, from: world.at(0), to: world.at(400))
        _ = try await library.mixedSoundCount(ofApps: [Self.apps[2]])
        _ = try await library.holdsRecordings(ofApps: [Self.apps[2]])
        let request = try await library.requestDeletion(ofApps: [Self.apps[2]], at: world.at(250))
        _ = try await library.runDeletions()[request]
        _ = await library.purge(before: world.at(50))
        let clear = try await library.requestDeletion(ofApps: nil, at: world.at(150))
        _ = try await library.runDeletions()[clear]
    }

    /// A statement on one line, each run of white space one space.
    private static func oneLine(_ sql: String) -> String {
        sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The names a statement gives the table `span`.
    private static func namesOfSpan(in sql: String) -> Set<String> {
        let words: Set<String> = ["WHERE", "ON", "JOIN", "CROSS", "LEFT", "INNER", "ORDER", "GROUP", "LIMIT", "SET", "USING", "INDEXED", "NOT", "AND", "OR", "UNION"]
        var names: Set<String> = ["span"]
        for match in sql.matches(of: /\bspan\s+(?:AS\s+)?(\w+)/.ignoresCase()) where !words.contains(String(match.1).uppercased()) {
            names.insert(String(match.1))
        }
        return names
    }

    /// The lines of a plan that read rows of `span`: by name, what follows the name.
    private static func spanReads(of plan: [String], in sql: String) -> [(line: String, how: String)] {
        let names = namesOfSpan(in: sql)
        return plan.compactMap { line in
            guard let match = line.firstMatch(of: /(?:SCAN|SEARCH) (\w+)(.*)/), names.contains(String(match.1)),
                  !match.2.contains("VIRTUAL TABLE") else { return nil }
            return (line, String(match.2))
        }
    }

    /// The statements that read an index of one kind of span with no constraint, by design, each
    /// by a part of its text and the index. The list of sites (`sites()`) reads every window in
    /// front. A search with a window condition and no words
    /// (`framesByWindow`) reads every window. The deletion of an app's frames and markers matches
    /// each window's app in lowercase, which no index holds. The first app of `applications()`,
    /// of the apps that keep their rows when recordings go (`deleteOrphanedRows`), and the first
    /// process that used sound, whose times an agent's permission gathers, is the first entry of
    /// an index; each step after it is a search of that index from the one before.
    private static let scansByDesign: [(statement: String, index: String)] = [
        ("WITH RECURSIVE recorded(bundleID) AS ( SELECT MIN(json_extract(value, '$.bundleID')) FROM span WHERE kind = 'window' UNION ALL", "span_windowApplication"),
        ("WITH RECURSIVE recorded(bundleID) AS ( SELECT MIN(json_extract(value, '$.bundleID')) FROM span UNION ALL", "span_bundleID"),
        ("WITH RECURSIVE recorded(identifier) AS ( SELECT MIN(identifier) FROM span INDEXED BY span_soundUse", "span_soundUse"),
        ("SELECT seen.host, site.icon FROM", "span_frontWindow"),
        ("FROM span AS latest JOIN frame", "span_windowApplication"),
        ("SELECT DISTINCT chunkID FROM (SELECT frame.id, frame.chunkID FROM span AS window", "span_windowApplication"),
        ("SELECT EXISTS (SELECT frame.id, frame.chunkID FROM span AS window", "span_windowApplication"),
        ("DELETE FROM marker WHERE date < ?2 AND marker.date IN (SELECT marker.date FROM span AS shown", "span_windowApplication"),
    ]

    /// No statement the app runs most reads every span, or the spans of a kind by an index that
    /// begins with the kind: a span is found by its key, its time or an index made for the
    /// statement. A read of an index with no constraint, by SCAN or by SEARCH, may read every
    /// entry; only the statements of `scansByDesign` do so, and only of their index. The index
    /// of the longest uncertainty of a kind is used, by its kind alone, only by the statements
    /// that hold its condition.
    @Test func noStatementReadsEverySpanOrEverySpanOfAKind() async throws {
        let world = try await makeWorld()
        try await exercise(world)
        let plans = await world.library.preparedPlans()
        #expect(plans.count > 150)
        var faults: [String] = []
        for (sql, plan) in plans {
            guard case .success(let lines) = plan else {
                faults.append("cannot plan: \(sql.prefix(200))")
                continue
            }
            for read in Self.spanReads(of: lines, in: sql) {
                let constraint = read.how.firstMatch(of: /\(([^()]*)\)/).map { String($0.1) }
                // SQLite reads one row for the highest or lowest key alone, by its min/max optimization.
                let isKeyEnd = read.line.contains("SEARCH ") && Self.oneLine(sql).wholeMatch(of: /SELECT (MAX|MIN)\(id\) FROM span/) != nil
                let isWhole = (read.line.contains("SCAN ") || constraint == nil) && !isKeyEnd
                    && !Self.scansByDesign.contains { Self.oneLine(sql).contains($0.statement) && read.how.contains("INDEX \($0.index)") }
                let isByKind = constraint?.hasPrefix("kind") == true
                let isResolution = read.how.contains("INDEX span_resolution") && constraint == "kind=?"
                    && sql.contains("kind IN ('\(SpanRecord.windowKind)', '\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)')")
                if isWhole || (isByKind && !isResolution) {
                    faults.append("\(read.line) in: \(sql.replacingOccurrences(of: "\n", with: " ").prefix(300))")
                }
            }
        }
        #expect(faults.isEmpty, "\(faults.joined(separator: "\n"))")
        try await world.library.close()
    }

    /// The statements the app runs most use the index made for each.
    @Test func theStatementsRunMostUseTheirIndexes() async throws {
        let world = try await makeWorld()
        try await exercise(world)
        let plans = await world.library.preparedPlans()
        func plan(of fragment: String) -> [String] {
            let found = plans.filter { Self.oneLine($0.sql).contains(fragment) }
            #expect(!found.isEmpty, "no statement holds \(fragment)")
            return found.flatMap { (try? $0.plan.get()) ?? ["cannot plan"] }
        }
        // The apps, one index search each.
        let apps = plan(of: "WITH RECURSIVE recorded(bundleID)")
        #expect(apps.contains("SEARCH span USING INDEX span_windowApplication (<expr>>?)"), "\(apps)")
        // An agent's apps by the same statement, never over the permitted rows, which would
        // read every window of each excluded app.
        #expect(plans.filter { Self.oneLine($0.sql).contains("recorded(bundleID) AS ( SELECT MIN(json_extract(value, '$.bundleID')) FROM span WHERE kind = 'window'") }.count == 1)
        // The sites, from the windows in front.
        #expect(plan(of: "SELECT seen.host, site.icon").contains("SCAN span USING INDEX span_frontWindow"))
        // A search kept to apps: each kind of what they showed or said by its index of apps.
        let byApps = plan(of: "FROM span AS held WHERE held.kind = 'window' AND (json_extract(held.value, '$.bundleID') IN")
        for index in ["span_bundleID", "span_windowContentApplication", "span_speechApplication"] {
            #expect(byApps.contains { $0.contains("SEARCH held USING INDEX \(index)") }, "\(byApps)")
        }
        // The speech of deleted sounds, by the index of their sounds.
        #expect(plan(of: "DELETE FROM span WHERE kind = 'speech' AND json_extract(value, '$.sound') IN").contains("SEARCH span USING INDEX span_sound (<expr>=?)"))
        // The deletion runner: the longest uncertainty of a kind, and the uses of sound by kind.
        #expect(plan(of: "SELECT MAX(resolution) FROM span WHERE kind IN").contains { $0.contains("SEARCH span USING COVERING INDEX span_resolution (kind=?)") })
        #expect(plan(of: "SELECT COUNT(*) FROM sound WHERE track = 'mixed'").contains("SEARCH use USING INDEX span_resolution (kind=?)"))
        // The stretches to cut out of a sound of the microphone: the uses by their time.
        let cuts = plan(of: "SELECT MAX(use.startDate - use.resolution, ?2), MIN(COALESCE(use.endDate, 1e300) + use.resolution, ?3) FROM spanTime AS held")
        #expect(cuts.contains { $0.hasPrefix("SCAN held VIRTUAL TABLE") } && cuts.contains("SEARCH use USING INTEGER PRIMARY KEY (rowid=?)"), "\(cuts)")
        // An agent's permission: the processes that used sound, one index search each.
        let processes = plan(of: "WITH RECURSIVE recorded(identifier)")
        #expect(processes.contains("SEARCH span USING INDEX span_soundUse (identifier>?)"), "\(processes)")
        // An agent's search kept to sites: the spans of a part by their key.
        let sites = plan(of: "held.id > ?4 AND held.id <= ?5")
        #expect(sites.contains { $0.contains("USING INTEGER PRIMARY KEY (rowid>? AND rowid<?)") }, "\(sites)")
        // The walk to a link of a site or an app, for the person and for an agent: the windows
        // in front, or an app's, from the last one read.
        let walks = plan(of: "(startDate, id) < (?3, ?4)")
        #expect(walks.contains { $0.hasPrefix("SEARCH span ") } && walks.contains { $0.hasPrefix("SEARCH item ") }, "\(walks)")
        #expect(walks.contains { $0.contains("USING INDEX span_frontWindow ((startDate,rowid)<(?,?))") }, "\(walks)")
        #expect(walks.contains { $0.contains("USING INDEX span_windowApplication (<expr>=? AND <expr>=? AND (startDate,rowid)<(?,?))") }, "\(walks)")
        try await world.library.close()
    }
}
