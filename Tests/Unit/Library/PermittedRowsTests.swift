import Foundation
import Synchronization
import Testing
@testable import App

/// What an agent's call reads of the library while apps are excluded (`PermittedRows`).
@Suite(.temporaryFolder) struct PermittedRowsTests {
    private static let vault = "com.example.vault"
    private static let apps: Set<String> = [vault]
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func date(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    private func makeLibrary() async throws -> (library: Library, device: Int64) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PermittedRowsTests-\(UUID().uuidString)"))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        return (library, try await library.deviceID(identifier: "test-device", model: "Test"))
    }

    private func tools(_ library: Library, excluding excluded: Set<String>) -> AgentTools {
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        return AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links"
        )
    }

    private func asAgent<Answer: Sendable>(
        _ library: Library, hiding apps: Set<String> = apps, _ body: @Sendable (isolated Library) throws -> Answer
    ) async throws -> Answer {
        try await Library.$hiddenApps.withValue(ExcludedApps(apps)) { try await library.read(body) }
    }

    private func window(_ id: Int64, _ app: String, from first: Double, to last: Double?, title: String? = nil, isFront: Bool = true, device: Int64) -> SpanRecord {
        SpanRecord(
            id: id, kind: SpanRecord.windowKind, deviceID: device, startDate: date(first), endDate: last.map(date), resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowValue(
                bundleID: app, applicationName: app, title: title, url: "https://\(app.lowercased()).test/page", displayID: 1, frame: nil, isFront: isFront
            )), source: "test"
        )
    }

    // MARK: As if never recorded

    /// A day of made-up records, and for each whether it may be given, worked out here without
    /// the library: by who a record is of, and by the times of the excluded app.
    private struct Records {
        struct Generator: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var value = state
                value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
                value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
                return value ^ (value >> 31)
            }
        }

        static let length = 1_200.0
        static let words = ["harbor", "lantern", "ferry", "osprey"]
        var spans: [(record: SpanRecord, text: TextReading?, isGiven: Bool)] = []
        var frames: [(record: FrameRecord, word: String, isGiven: Bool)] = []
        var events: [(record: EventRecord, isGiven: Bool)] = []
        var speech: [(track: SoundTrack, sentences: [(start: Double, end: Double, word: String, isGiven: Bool)])] = []
        var markers: [Double] = []
        /// When the excluded app used sound, as widely as it can have: in order and apart.
        var excludedSound: [(start: Double, end: Double)] = []
    }

    private func generate(seed: UInt64, device: Int64) -> Records {
        var random = Records.Generator(state: seed), records = Records(), id: Int64 = 0
        let apps = ["com.example.Editor", "com.example.Viewer", "com.example.Vault", "COM.example.VAULT"]
        func isVault(_ app: String) -> Bool { app.lowercased() == Self.vault }
        func word() -> String { Records.words.randomElement(using: &random)! }
        func app() -> String { apps.randomElement(using: &random)! }
        var screen: [(Double, Double)] = [], sound: [(Double, Double)] = []
        func add(_ kind: String, _ app: String, _ first: Double, _ last: Double, resolution: Double = 0, identifier: String? = nil, value: some Encodable, text: TextReading? = nil, isGiven: Bool? = nil) {
            id += 1
            records.spans.append((SpanRecord(
                id: id, kind: kind, deviceID: device, startDate: date(first), endDate: date(last), resolution: resolution, identifier: identifier,
                value: StateReading.encoded(value), source: "test"
            ), text, isGiven ?? !isVault(app)))
        }
        // One window in front after another, with pictures taken of each.
        var time = 0.0, pictures: [(Double, Int64, String)] = []
        while time < Records.length {
            let app = app(), end = time + Double.random(in: 5...60, using: &random).rounded()
            add(SpanRecord.windowKind, app, time, end, value: WindowValue(
                bundleID: app, applicationName: app, title: word(), url: "https://\(app.lowercased()).test/\(word())", displayID: 1, frame: nil, isFront: true
            ))
            if isVault(app) { screen.append((time, end)) }
            var taken = time
            while taken < end {
                pictures.append((taken, id, word()))
                taken += Double(Int.random(in: 2...25, using: &random))
            }
            time = end
        }
        for _ in 0..<40 {
            let first = Double(Int.random(in: 0..<1_200, using: &random)), last = first + Double(Int.random(in: 1...30, using: &random)), app = app()
            switch Int.random(in: 0..<5, using: &random) {
            case 0:
                add(SpanRecord.windowKind, app, first, last, value: WindowValue(
                    bundleID: app, applicationName: app, title: nil, url: nil, displayID: 1, frame: nil, isFront: false
                ))
                if isVault(app) { screen.append((first, last)) }
            case 1:
                add(WindowContentSource.kind, app, first, last, value: WindowContentValue(bundleID: app, elementCount: 1), text: TextReading(windowLines: [word()]))
            case 2:
                add(SpanRecord.nowPlayingKind, app, first, last, identifier: "1", value: NowPlayingValue(bundleID: app, title: word()))
            case 3:
                let kind = Bool.random(using: &random) ? AudioStateSource.inputUseKind : AudioStateSource.outputUseKind
                // A process can work for another app. Its use is that app's, and its record names the process.
                let process = self.app(apps, using: &random), resolution = Double(Int.random(in: 0...5, using: &random))
                add(kind, app, first, last, resolution: resolution, identifier: process, value: ["bundleID": app], isGiven: !isVault(app) && !isVault(process))
                if isVault(app) { sound.append((first - resolution, last + resolution)) }
            default:
                records.events.append((EventRecord(
                    kind: InputEventRecorder.typedTextKind, deviceID: device, date: date(first), identifier: nil,
                    value: StateReading.encoded(["bundleID": app, "text": word()]), source: "test"
                ), !isVault(app)))
            }
        }
        for (index, picture) in pictures.enumerated() {
            let isHidden = screen.contains { $0.0 <= picture.0 && picture.0 < $0.1 }
            records.frames.append((
                FrameRecord(id: Int64(index + 1), date: date(picture.0), chunkID: 1, chunkIndex: index, windowSpanID: picture.1), picture.2, !isHidden
            ))
        }
        for track in [SoundTrack.microphone, .mixed, .application("com.example.Viewer"), .application("com.example.Vault")] {
            var sentences: [(start: Double, end: Double, word: String, isGiven: Bool)] = [], time = 0.0
            while true {
                let first = time + Double(Int.random(in: 1...80, using: &random)), last = first + Double(Int.random(in: 1...9, using: &random))
                guard last < Records.length else { break }
                let isGiven = switch track {
                case .application(let app): !isVault(app)
                default: !sound.contains { $0.0 < last && $0.1 > first }
                }
                sentences.append((first, last, word(), isGiven))
                time = last
            }
            records.speech.append((track, sentences))
        }
        for use in sound.sorted(by: { $0.0 < $1.0 }) {
            if let last = records.excludedSound.last, use.0 <= last.end {
                records.excludedSound[records.excludedSound.count - 1].end = max(last.end, use.1)
            } else {
                records.excludedSound.append((use.0, use.1))
            }
        }
        records.markers = (0..<12).map { _ in Double(Int.random(in: 0..<1_200, using: &random)) }
        return records
    }

    private func app(_ apps: [String], using random: inout Records.Generator) -> String { apps.randomElement(using: &random)! }

    private func store(_ records: Records, givenOnly: Bool, in library: Library, device: Int64) async throws {
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for span in records.spans where span.isGiven || !givenOnly { _ = try await library.insert(span.record, text: span.text) }
        for frame in records.frames where frame.isGiven || !givenOnly {
            try await library.insert(frame.record)
            try await library.setReading(
                TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: frame.word)]), forFrame: frame.record.id
            )
        }
        try await library.sealChunk(id: 1, frameCount: records.frames.count, byteCount: 1)
        for event in records.events where event.isGiven || !givenOnly { try await library.insert(event.record) }
        for (track, sentences) in records.speech {
            var parts: [(start: Double, end: Double)] = [(0, Records.length)]
            if givenOnly {
                if case .application(let app) = track {
                    if app.lowercased() == Self.vault { continue }
                } else {
                    // Recording stops while an excluded app uses sound, and begins a new sound after it.
                    parts = []
                    var first = 0.0
                    for use in records.excludedSound {
                        if use.start > first { parts.append((first, use.start)) }
                        first = max(first, use.end)
                    }
                    if first < Records.length { parts.append((first, Records.length)) }
                }
            }
            for part in parts {
                let sound = try await library.beginSound(track, at: date(part.start))
                try await library.endSound(id: sound.id, at: date(part.end), byteCount: 1)
                try await library.storeTestSpeech(sentences.filter { ($0.isGiven || !givenOnly) && $0.start >= part.start && $0.end <= part.end }.map {
                    HeardSpeech(startDate: date($0.start), endDate: date($0.end), text: $0.word)
                }, forSound: sound.id, deviceID: device)
            }
        }
        for marker in records.markers { try await library.addMarker(at: date(marker)) }
    }

    /// Everything an agent is told while an app is excluded is what it would be told by a
    /// library in which nothing of that app was ever recorded.
    @Test(.timeLimit(.minutes(5)), arguments: 1...12 as ClosedRange<UInt64>)
    func anAgentReadsALibraryInWhichTheAppWasNeverRecorded(seed: UInt64) async throws {
        let (whole, device) = try await makeLibrary(), (given, sameDevice) = try await makeLibrary()
        #expect(device == sameDevice)
        let records = generate(seed: seed, device: device)
        try await store(records, givenOnly: false, in: whole, device: device)
        try await store(records, givenOnly: true, in: given, device: device)
        let closed = tools(whole, excluding: Self.apps), reference = tools(given, excluding: [])

        func time(_ seconds: Double) -> JSONValue { .string(LibraryLink.format(date(seconds))) }
        var asked: [(String, [String: JSONValue])] = [("apps", [:]), ("people", [:]), ("devices", [:])]
        let periods: [String: JSONValue] = ["from": time(300), "to": time(420)]
        for other: [String: JSONValue] in [
            ["limit": 1], ["limit": 3], ["limit": 100], ["markers": true], ["markers": true, "limit": 2], ["apps": ["com.example.Viewer"]],
            ["sites": ["com.example.editor.test"], "limit": 2], periods, periods.merging(["limit": 1]) { $1 },
        ] { asked.append(("search", other)) }
        for word in [nil] + Records.words.map(Optional.some) {
            for other: [String: JSONValue] in [["markers": true], ["apps": ["com.example.Vault"]], ["sites": ["com.example.vault.test"]]] {
                asked.append(("search", other.merging(word.map { ["query": .string($0)] } ?? [:]) { $1 }))
            }
        }
        asked.append(("timeline", ["from": time(0), "to": time(Records.length), "include": ["windows", "notRecorded", "states", "speech", "events"], "limit": 2000]))
        for second in stride(from: 0.0, to: Records.length, by: 37) + records.markers { asked.append(("moment", ["link": time(second)])) }
        for link in ["com.example.editor", "com.example.vault"].map({ LibraryLink.site(host: "\($0).test") })
            + [LibraryLink.app(bundleID: "com.example.Editor"), .app(bundleID: "com.example.Vault"), .app(bundleID: "COM.example.VAULT")]
            + Records.words.map({ LibraryLink.passage(TextReading.Passage(part: .title, text: $0).hash) })
            + records.spans.prefix(30).map({ LibraryLink.span($0.record.uuid) }) {
            asked.append(("moment", ["link": .string(link.url(scheme: "test-links").absoluteString)]))
        }
        // A sentence is made with an identity of its own in each library.
        let sentences = try Regex(#"test-links:\\?/\\?/span\\?/[0-9a-f-]+"#)
        let known = Set(records.spans.map { LibraryLink.span($0.record.uuid).url(scheme: "test-links").absoluteString })
        func text(_ answer: [String: JSONValue]) -> String {
            (answer["content"]?.array?.first?["text"]?.string ?? "").replacing(sentences) { match in
                let link = String(match.output[0].substring ?? "").replacing("\\/", with: "/")
                return known.contains(link) ? link : "sentence"
            }
        }
        for (tool, arguments) in asked {
            let answer = await closed.call(tool, arguments: arguments), expected = await reference.call(tool, arguments: arguments)
            let given = text(answer), wanted = text(expected)
            let same = given.commonPrefix(with: wanted).count
            #expect(
                given == wanted && answer["isError"] == expected["isError"],
                "\(tool) \(arguments)\n\(given.dropFirst(max(0, same - 200)).prefix(600))\n\(wanted.dropFirst(max(0, same - 200)).prefix(600))"
            )
        }
        // A search by words finds the same moments in the same order, at every limit.
        func moments(_ results: [SearchResult]) -> [String] {
            results.flatMap { [$0] + $0.others }.map { "\($0.date) \(String(describing: $0.frame?.id)) \($0.reasons)" }
        }
        for text in Records.words + ["harbor lantern", "fer"] {
            var inApp = SearchQuery(text: text), atSite = inApp, inPeriod = inApp
            inApp.bundleIDs = ["com.example.Viewer"]
            atSite.hosts = ["com.example.editor.test"]
            inPeriod.period = DateInterval(start: date(300), end: date(420))
            for query in [SearchQuery(text: text), inApp, atSite, inPeriod] {
                let found = moments(try await whole.search(query, hiding: Self.apps)), wanted = moments(try await given.search(query, hiding: Self.apps))
                #expect(found == wanted, "\(query)")
                for limit in [1, 3] {
                    let first = try await whole.search(query, limit: limit, hiding: Self.apps)
                    #expect(moments(first) == moments(try await given.search(query, limit: limit, hiding: Self.apps)), "\(query)")
                }
            }
        }
        try await whole.close()
        try await given.close()
    }

    // MARK: Statements

    /// An agent's statement reads the tables of records only through their definitions, reads
    /// no table that has no rule, and writes nothing.
    @Test func aStatementThatCouldReadAHiddenRowIsRefused() async throws {
        let (library, device) = try await makeLibrary()
        _ = try await library.insert(window(1, Self.vault, from: 0, to: 10, device: device))
        _ = try await library.insert(window(2, "com.example.Editor", from: 10, to: 20, device: device))
        func identifiers(_ sql: String) async throws -> [Int64] {
            try await asAgent(library) { library in try library.testDatabase().query(sql) { $0.integer(0) } }
        }
        for sql in [
            "SELECT id FROM span", "SELECT s.id FROM span AS s", "SELECT span.id FROM span INDEXED BY span_reading WHERE json_extract(value, '$.reading') IS NOT NULL UNION SELECT 2",
            "WITH chosen AS (SELECT id FROM span) SELECT id FROM chosen", "SELECT (SELECT MAX(id) FROM span)",
            "WITH RECURSIVE next(id) AS (SELECT 2 UNION SELECT span.id FROM span JOIN next ON span.id = next.id) SELECT id FROM next",
        ] {
            #expect(try await identifiers(sql) == [2], "\(sql)")
        }
        for sql in [
            "SELECT id FROM main.span", "SELECT COUNT(*) FROM main.span", "SELECT id FROM main.event", "SELECT id FROM main.frame", "SELECT id FROM main.sound",
            "SELECT spanID FROM main.importOrigin", "SELECT name FROM property", "SELECT rootpage FROM sqlite_schema", "DELETE FROM marker RETURNING id",
            "INSERT INTO marker (date) VALUES (1) RETURNING id",
        ] {
            await #expect(throws: (any Error).self, "\(sql)") { try await identifiers(sql) }
            // Nor is it run as the user's, once that is compiled.
            _ = try? await library.read { library in try library.testDatabase().query(sql) { $0.integer(0) } }
            await #expect(throws: (any Error).self, "\(sql)") { try await identifiers(sql) }
        }
        // The user reads and writes as before.
        #expect(try await library.read { library in try library.testDatabase().query("SELECT id FROM span ORDER BY id") { $0.integer(0) } } == [1, 2])
        #expect(try await library.read { library in try library.testDatabase().query("SELECT name FROM property LIMIT 0") { $0.text(0) } } == [])
    }

    /// Each tool reads the records through the definitions, in every statement it prepares.
    @Test(.timeLimit(.minutes(1))) func everyStatementOfACallHasTheDefinitions() async throws {
        let (library, device) = try await makeLibrary()
        let records = generate(seed: 99, device: device)
        try await store(records, givenOnly: false, in: library, device: device)
        // What the user's own reading and the upkeep prepare comes first.
        _ = try await library.search(SearchQuery(text: "harbor"))
        _ = try await library.moment(at: date(10))
        let closed = tools(library, excluding: Self.apps)
        _ = await closed.call("moment", arguments: ["link": .string(LibraryLink.format(date(10)))])
        let before = try await library.preparedStatements()
        for (tool, arguments) in [
            ("search", ["query": "harbor lantern"]), ("search", ["markers": true]), ("search", ["apps": ["com.example.Viewer"], "people": ["a"]]),
            ("timeline", ["from": .string(LibraryLink.format(date(0))), "to": .string(LibraryLink.format(date(60))), "include": ["speech", "events", "states"]]),
            ("apps", [:]), ("people", [:]), ("devices", [:]), ("moment", ["link": "test-links://app/com.example.Editor"]),
        ] as [(String, [String: JSONValue])] {
            let answer = await closed.call(tool, arguments: arguments)
            // Nobody has this address.
            #expect(answer["isError"] == false || arguments["people"] != nil, "\(tool) \(answer)")
        }
        let ruled = /\b(?:FROM|JOIN)\s+(?:main\.)?(?:span|event|frame|sound|conversation|interaction|interactionParticipant|importOrigin)\b/
        let new = try await library.preparedStatements().subtracting(before).filter { $0.contains(ruled) }
        #expect(!new.isEmpty)
        // The gate reads the excluded app's own records, to judge by them. The keys of a part of
        // a table, and where it ends, are counted alone.
        let ends = /^SELECT (id|readingID|date|startDate) FROM \w+ WHERE (?:windowSpanID = \?\d AND )?\1 [^()]* ORDER BY \1( DESC)? LIMIT (?:1 OFFSET \d+|\?\d)$/
        for sql in new where !sql.contains("AS NOT MATERIALIZED") && sql.wholeMatch(of: ends) == nil {
            #expect(sql.contains("FROM span") && (sql.contains("kind IN") || sql.contains("$.bundleID")), "\(sql)")
        }
    }

    // MARK: Times

    /// The times of an excluded app's windows are kept in memory. They follow each change of
    /// the log, also one that is undone, and a change of the excluded apps.
    @Test(.timeLimit(.minutes(1))) func theHiddenTimesFollowTheLogAndTheExcludedApps() async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        _ = try await library.insert(window(1, "com.example.Editor", from: 0, to: 500, device: device))
        for id in 0..<5 as Range<Int64> {
            try await library.insert(FrameRecord(id: id + 1, date: date(Double(id) * 100), chunkID: 1, chunkIndex: Int(id), windowSpanID: 1))
        }
        try await library.sealChunk(id: 1, frameCount: 5, byteCount: 1)
        func frames(_ apps: Set<String> = Self.apps) async throws -> [Int64] {
            try await asAgent(library, hiding: apps) { library in try library.testDatabase().query("SELECT id FROM frame ORDER BY id") { $0.integer(0) } }
        }
        #expect(try await frames() == [1, 2, 3, 4, 5])
        _ = try await library.insert(window(2, Self.vault, from: 50, to: 150, isFront: false, device: device))
        #expect(try await frames() == [1, 3, 4, 5])
        _ = try await library.insert(window(3, "com.example.other", from: 250, to: nil, isFront: false, device: device))
        #expect(try await frames(["com.example.other"]) == [1, 2, 3])
        #expect(try await frames([Self.vault, "com.example.other"]) == [1, 3])
        #expect(try await frames() == [1, 3, 4, 5])
        // A deletion that fails is undone, and so is what it changed of the times.
        let database = try SQLiteDatabase.beside(library)
        try await library.commit()
        try database.execute("CREATE TRIGGER stop BEFORE INSERT ON deletedPeriod BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        #expect(await !library.purge(before: date(160)).isComplete)
        #expect(try await frames() == [1, 3, 4, 5])
        try database.execute("DROP TRIGGER stop")
        // The movie holds the cutoff and stays whole. Nothing from before a minute after its start is given.
        try await library.purge(before: date(160)).requireComplete()
        #expect(try await library.read { library in try library.testDatabase().query("SELECT COUNT(*) FROM frame") { $0.integer(0) } } == [5])
        #expect(try await frames() == [3, 4, 5])
        try await library.close()
    }

    /// The excluded app's window was open for a long time, with many pictures of then. The
    /// latest permitted picture is looked for from before that time, without a step for each.
    @Test(.timeLimit(.minutes(1))) func theLatestPermittedPictureIsFoundBehindALongHiddenTime() async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        _ = try await library.insert(window(1, "com.example.Editor", from: 0, to: nil, title: "harbor", device: device))
        for id in 1...2_000 as ClosedRange<Int64> {
            try await library.insert(FrameRecord(id: id, date: date(Double(id)), chunkID: 1, chunkIndex: Int(id) - 1, windowSpanID: 1))
        }
        try await library.sealChunk(id: 1, frameCount: 2_000, byteCount: 1)
        _ = try await library.insert(window(2, Self.vault, from: 10.5, to: 1_990.5, isFront: false, device: device))
        let found = try await asAgent(library) { library in (try library.frame(at: date(1_980))?.id, try library.frame(at: date(1_995))?.id) }
        #expect(found == (10, 1_995))
        let closed = tools(library, excluding: Self.apps)
        let answer = await closed.call("moment", arguments: ["link": .string(LibraryLink.format(date(1_980)))])
        let moment = try JSONDecoder().decode(JSONValue.self, from: Data(#require(answer["content"]?.array?.first?["text"]?.string).utf8))
        // It comes with its own time.
        #expect(moment["screens"]?.array?.first?["time"]?.string == AgentTools.format(date(10)))
    }

    // MARK: Beside the user

    /// An agent's apps are the user's, in the same order and with the same names, without
    /// the excluded ones, whatever the case of their identifiers.
    @Test(.timeLimit(.minutes(1))) func anAgentsAppsAreTheUsersWithoutTheExcludedOnes() async throws {
        let (library, device) = try await makeLibrary()
        let apps = ["com.example.Editor", "com.example.VAULT", "com.example.Mail", Self.vault, "com.example.Notes"]
        var id: Int64 = 0
        for (index, app) in apps.enumerated() {
            for step in 0..<3 {
                id += 1
                let first = Double(index * 100 + step * 10)
                _ = try await library.insert(window(id, app, from: first, to: first + 5, title: "\(app) \(step)", isFront: step != 2, device: device))
            }
        }
        id += 1
        _ = try await library.insert(window(id, "com.example.Background", from: 1_000, to: 1_005, isFront: false, device: device))
        let users = try await library.applications()
        #expect(users.map(\.bundleID) == ["com.example.Notes", Self.vault, "com.example.Mail", "com.example.VAULT", "com.example.Editor"])
        #expect(users.allSatisfy { $0.name == $0.bundleID })
        let agents = try await asAgent(library) { try $0.applications() }
        let expected = users.filter { !$0.bundleID.lowercased().hasPrefix("com.example.vault") }
        #expect(agents.map(\.bundleID) == expected.map(\.bundleID))
        #expect(agents.map(\.name) == expected.map(\.name))
    }

    /// An agent's search brings the word index up to date with every word, also of the
    /// excluded app, and leaves what the user's next search is kept to as it was.
    @Test(.timeLimit(.minutes(1))) func anAgentsSearchTakesNothingFromTheUsers() async throws {
        let (library, device) = try await makeLibrary()
        let records = generate(seed: 5, device: device)
        try await store(records, givenOnly: false, in: library, device: device)
        let closed = tools(library, excluding: Self.apps)
        _ = try await closed.search(["query": "harbor"])
        let period = DateInterval(start: date(100), end: date(900))
        var answers: [[SearchResult]] = []
        for _ in 0..<2 {
            for word in Records.words { answers.append(try await library.search(SearchQuery(text: word, period: period))) }
            for word in Records.words {
                _ = try await closed.search(["query": .string(word), "from": .string(LibraryLink.format(period.start)), "to": .string(LibraryLink.format(period.end))])
            }
        }
        #expect(answers.prefix(4).map { $0.map(\.id) } == answers.suffix(4).map { $0.map(\.id) })
        // What a library that no agent asked gives.
        let (alone, _) = try await makeLibrary()
        try await store(records, givenOnly: false, in: alone, device: device)
        for (word, answer) in zip(Records.words, answers) {
            #expect(try await alone.search(SearchQuery(text: word, period: period)).map(\.date) == answer.map(\.date))
        }
    }

    /// What an agent's search of the whole library is kept to is extended by what was recorded
    /// since the last one. It is then the same as when it is worked out again.
    @Test(.timeLimit(.minutes(1))) func theScopeOfAnAgentsSearchFollowsWhatIsRecorded() async throws {
        let (library, device) = try await makeLibrary()
        try await store(generate(seed: 3, device: device), givenOnly: false, in: library, device: device)
        func identifiers(_ apps: Set<String>) async throws -> [[Int64]] {
            try await Library.$hiddenApps.withValue(ExcludedApps(apps)) {
                let scope = try #require(try await library.scope(of: SearchQuery(text: "harbor"), periods: nil, withPictures: false))
                return [scope.readings.identifiers, scope.entries.identifiers]
            }
        }
        /// Compares, and returns how many entries there are.
        func check(_ comment: Comment) async throws -> Int {
            let kept = try await identifiers(Self.apps)
            let expected = try await expectedText(of: library, withPictures: false)
            #expect(kept == [expected.readings.keys.sorted(), expected.entries.keys.sorted()], comment)
            // Another set of apps makes the library forget it.
            _ = try await identifiers([Self.vault, "com.example.other"])
            let again = try await identifiers(Self.apps)
            #expect(kept == again, comment)
            return kept[1].count
        }
        var count = try await check("as first recorded")
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(2_000)))
        _ = try await library.insert(window(901, "com.example.Editor", from: 2_000, to: nil, title: "a new title", device: device))
        for (id, seconds) in [(901, 2_000.0), (902, 2_010), (903, 2_020)] as [(Int64, Double)] {
            try await library.insert(FrameRecord(id: id, date: date(seconds), chunkID: 2, chunkIndex: Int(id) - 901, windowSpanID: 901))
        }
        #expect(try await check("a window") == count + 1)
        func read(_ frame: Int64, _ text: String) async throws {
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: frame)
        }
        count = try await check("no text yet")
        try await read(901, "quokka")
        #expect(try await check("a picture that was read") == count + 1)
        try await read(901, "numbat")
        #expect(try await check("a picture that was read again") == count + 1)
        // A hidden picture shows a text of its own, and one that a permitted picture shows later.
        _ = try await library.insert(window(902, Self.vault, from: 2_010, to: 2_015, isFront: false, device: device))
        try await read(902, "bilby")
        #expect(try await check("a hidden picture") == count + 1)
        try await read(903, "bilby")
        #expect(try await check("the same text in a permitted picture") == count + 2)
        let sound = try await library.beginSound(.microphone, at: date(2_000))
        try await library.endSound(id: sound.id, at: date(2_030), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(2_022), endDate: date(2_024), text: "dugong")], forSound: sound.id, deviceID: device)
        #expect(try await check("a sentence") == count + 3)
        try await library.purge(before: date(2_000)).requireComplete()
        #expect(try await check("after a deletion") < count)
        try await library.close()
    }

    /// What the permitted rows show, and when each text was last shown.
    private struct ShownText: Equatable, CustomStringConvertible {
        var readings: [Int64: Recency.Key] = [:]
        var entries: [Int64: Recency.Key] = [:]
        var pictures: Set<Int64> = []

        var description: String { "\(readings.count) readings, \(entries.count) entries, \(pictures.count) pictures" }
    }

    private func permittedText(
        of library: Library, hiding apps: Set<String> = apps, withPictures: Bool = true, partSize: Int = 1_000_000,
        pause: @Sendable () async throws -> Void = {}
    ) async throws -> ShownText {
        try await Library.$hiddenApps.withValue(ExcludedApps(apps)) {
            let scope = try #require(try await library.scopeOfPermittedText(withPictures: withPictures, partSize: partSize, pause: pause))
            let lastShown = try #require(scope.lastShown)
            return ShownText(
                readings: Dictionary(uniqueKeysWithValues: scope.readings.identifiers.map { ($0, lastShown.readings[$0]) }),
                entries: Dictionary(uniqueKeysWithValues: scope.entries.identifiers.map { ($0, lastShown.entries[$0]) }),
                pictures: Set(scope.pictures?.identifiers ?? [])
            )
        }
    }

    /// The same, worked out here from each permitted row by itself, in one statement for each
    /// table: what the rows say, with no cache and no part of it corrected.
    private func expectedText(of library: Library, hiding apps: Set<String> = apps, withPictures: Bool = true) async throws -> ShownText {
        try await asAgent(library, hiding: apps) { library in
            let database = try library.testDatabase()
            var text = ShownText()
            func show(_ reading: Int64, _ key: Recency.Key) { text.readings[reading] = max(text.readings[reading] ?? Recency.Key(), key) }
            for row in try database.query("SELECT readingID, date, id FROM frame WHERE readingID IS NOT NULL", map: { ($0.integer(0), $0.double(1), $0.integer(2)) }) {
                show(row.0, Recency.key(at: row.1, in: .picture, row: row.2))
            }
            for row in try database.query(
                "SELECT json_extract(value, '$.reading'), startDate, kind, id FROM span WHERE json_extract(value, '$.reading') IS NOT NULL",
                map: { ($0.integer(0), $0.double(1), $0.text(2), $0.integer(3)) }
            ) {
                show(row.0, Recency.key(at: row.1, in: .init(ofSpan: row.2), row: row.3))
            }
            for row in try database.query(
                """
                SELECT readingID, entryID, position FROM readingPassage WHERE entryID IS NOT NULL
                UNION ALL SELECT descriptionID, id, 0 FROM entry WHERE passageID IS NULL
                """, map: { ($0.integer(0), $0.integer(1), $0.integer(2)) }
            ) {
                guard let reading = text.readings[row.0] else { continue }
                let key = Recency.key(reading, atPosition: row.2)
                text.entries[row.1] = max(text.entries[row.1] ?? Recency.Key(), key)
            }
            if withPictures {
                text.pictures = Set(try database.query("SELECT framePicture.pictureID FROM frame JOIN framePicture ON framePicture.frameID = frame.id") { $0.integer(0) })
            }
            return text
        }
    }

    /// Changes of every kind to what a library shows, one after another.
    private actor Changes {
        private let library: Library
        private let device: Int64
        private let frameCount: Int, spanCount: Int
        private var random: Records.Generator
        private var next = Int64(10_000)
        private let words = Records.words + ["quokka", "numbat", "bilby"]
        private(set) var count = 0

        init(library: Library, device: Int64, seed: UInt64, frameCount: Int, spanCount: Int) {
            (self.library, self.device, self.frameCount, self.spanCount) = (library, device, frameCount, spanCount)
            random = Records.Generator(state: seed &* 977)
        }

        private func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

        func make(_ number: Int) async throws {
            // As the recorder does, also while an agent's call is waiting.
            try await Library.$hiddenApps.withValue(nil) { for _ in 0..<number { try await change() } }
        }

        private func change() async throws {
            count += 1
            let frame = Int64.random(in: 1...Int64(frameCount), using: &random), word = words.randomElement(using: &random)!
            let picture = Int64.random(in: 1...12, using: &random), span = Int64.random(in: 1...Int64(spanCount), using: &random)
            next += 1
            switch Int.random(in: 0..<8, using: &random) {
            case 0, 1:
                let text = TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: word)])
                try await library.setReading(text, forFrame: frame)
            case 2: try await library.setNoText(forFrame: frame)
            case 3:
                _ = try await library.insert(SpanRecord(
                    id: next, kind: WindowContentSource.kind, deviceID: device, startDate: date(Double(next) - 9_500), endDate: date(Double(next) - 9_499),
                    resolution: 0, identifier: nil,
                    value: StateReading.encoded(WindowContentValue(bundleID: next % 3 == 0 ? PermittedRowsTests.vault : "com.example.Editor", elementCount: 1)), source: "test"
                ), text: TextReading(windowLines: [word]))
            case 4: try await library.read { try $0.testDatabase().run("DELETE FROM span WHERE id = ? AND kind != 'window'", span) }
            case 5: try await library.read { try $0.testDatabase().run("INSERT OR IGNORE INTO framePicture (frameID, pictureID, box) VALUES (?, ?, x'')", frame, picture) }
            case 6: try await library.read { try $0.testDatabase().run("DELETE FROM framePicture WHERE pictureID = ?", picture) }
            default: try await library.deleteReplacedText()
            }
        }
    }

    /// The text is worked out in parts, and the library is recorded to, and changed in every
    /// way, between them. The outcome is that of one part, and so is what is corrected later.
    @Test(.timeLimit(.minutes(2)), arguments: 1...8 as ClosedRange<UInt64>)
    func whatChangesWhileThePermittedTextIsWorkedOutIsCorrected(seed: UInt64) async throws {
        let (library, device) = try await makeLibrary()
        let records = generate(seed: seed, device: device)
        try await store(records, givenOnly: false, in: library, device: device)
        try await library.read { library in
            for id in 1...12 { try library.testDatabase().run("INSERT INTO picture (id, hash) VALUES (?, ?)", Int64(id), Data([UInt8(id)])) }
        }
        let changes = Changes(library: library, device: device, seed: seed, frameCount: records.frames.count, spanCount: records.spans.count)
        try await changes.make(40)
        for partSize in [7, 50] {
            let kept = try await permittedText(of: library, partSize: partSize) {
                // Not for ever, since each change is one more to correct.
                if await changes.count < 400 { try await changes.make(1) }
            }
            #expect(try await kept == expectedText(of: library))
            // Another set of apps makes the library forget it.
            _ = try await permittedText(of: library, hiding: [Self.vault, "com.example.other"])
            let again = try await permittedText(of: library)
            #expect(kept == again)
            try await changes.make(20)
            let corrected = try await permittedText(of: library, partSize: 3)
            #expect(try await corrected == expectedText(of: library))
            _ = try await permittedText(of: library, hiding: [Self.vault, "com.example.other"])
            #expect(try await permittedText(of: library) == corrected)
        }
        #expect(await changes.count > 150)
        try await library.close()
    }

    /// The work begins again when the times of an excluded app change. It does not go on for
    /// ever when they change each time.
    @Test(.timeLimit(.minutes(1))) func thePermittedTextIsWorkedOutAgainWhenTheHiddenTimesChange() async throws {
        let (library, device) = try await makeLibrary()
        try await store(generate(seed: 2, device: device), givenOnly: false, in: library, device: device)
        let pauses = Atomic(0)
        @Sendable func hide(_ place: Int) async throws {
            _ = try await library.insert(window(
                Int64(20_000 + place), Self.vault, from: Double(place * 10), to: Double(place * 10 + 5), isFront: false, device: device
            ))
        }
        let before = try await permittedText(of: library)
        _ = try await permittedText(of: library, hiding: ["com.example.other", Self.vault])
        let text = try await permittedText(of: library, partSize: 20) {
            if pauses.add(1, ordering: .relaxed).newValue == 12 { for place in 0..<40 { try await hide(place) } }
        }
        #expect(try await text == expectedText(of: library))
        _ = try await permittedText(of: library, hiding: ["com.example.other", Self.vault])
        #expect(try await permittedText(of: library) == text)
        #expect(text != before)
        _ = try await permittedText(of: library, hiding: ["com.example.other", Self.vault])
        await #expect(throws: (any Error).self) {
            _ = try await permittedText(of: library, hiding: [Self.vault], partSize: 20) {
                try await hide(1_000 + pauses.add(1, ordering: .relaxed).newValue)
            }
        }
        try await library.close()
    }

    /// A word that only the excluded app showed changes no answer: a search of every word
    /// gives what the search of a word nobody showed gives, and how often the excluded app
    /// showed a word changes which permitted match comes first no more than its absence does.
    /// In a period, words are weighed as in the whole permitted text.
    @Test(.timeLimit(.minutes(1))) func hiddenWordsChangeNoAgentsSearch() async throws {
        func library(_ texts: [(app: String, text: String)]) async throws -> Library {
            let (library, device) = try await makeLibrary()
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
            for (index, item) in texts.enumerated() {
                let id = Int64(index + 1)
                _ = try await library.insert(window(id, item.app, from: Double(index * 10), to: Double(index * 10 + 5), device: device))
                try await library.insert(FrameRecord(id: id, date: date(Double(index * 10 + 1)), chunkID: 1, chunkIndex: index, windowSpanID: id))
                try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: item.text)]), forFrame: id)
            }
            try await library.sealChunk(id: 1, frameCount: texts.count, byteCount: 1)
            return library
        }
        func found(_ words: String, limit: Int = 300, in library: Library) async throws -> [Double] {
            try await library.search(SearchQuery(text: words), limit: limit, hiding: Self.apps).map { $0.date.timeIntervalSince(start) }
        }
        let guessed = try await library([("com.example.Editor", "project"), (Self.vault, "project finch")])
        #expect(try await found("project finch", in: guessed) == [1])
        #expect(try await found("project zebra", in: guessed) == [1])
        #expect(try await found("finch", in: guessed) == [])
        let permitted: [(app: String, text: String)] = [("com.example.Editor", "alpha"), ("com.example.Notes", "beta")]
        let often = try await library(permitted + Array(repeating: (Self.vault, "beta"), count: 50))
        let never = try await library(permitted)
        for limit in [1, 2] {
            #expect(try await found("alpha beta", limit: limit, in: often) == found("alpha beta", limit: limit, in: never))
        }
        // In a period, words are weighed by the whole permitted text, as the user's are by the
        // whole index: the word that the earlier text holds often counts for less.
        let earlier = try await library(Array(repeating: ("com.example.Mail", "beta"), count: 50) + permitted)
        var inPeriod = SearchQuery(text: "alpha beta")
        inPeriod.period = DateInterval(start: date(500), end: date(600))
        let users = try await earlier.search(inPeriod, limit: 1).map { $0.date.timeIntervalSince(start) }
        #expect(users == [501])
        #expect(try await earlier.search(inPeriod, limit: 1, hiding: Self.apps).map { $0.date.timeIntervalSince(start) } == users)
        for library in [guessed, often, never, earlier] { try await library.close() }
    }

    /// Words that only the excluded app showed match in great number, and the one permitted
    /// match is still found, at any limit.
    @Test(.timeLimit(.minutes(1))) func hiddenMatchesPushOutNoResult() async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        _ = try await library.insert(window(1, "com.example.Editor", from: 0, to: 10, device: device))
        _ = try await library.insert(window(2, Self.vault, from: 10, to: 1_000, device: device))
        for id in 0..<700 as Range<Int64> {
            try await library.insert(FrameRecord(id: id + 1, date: date(Double(id == 0 ? 5 : 10 + id)), chunkID: 1, chunkIndex: Int(id), windowSpanID: id == 0 ? 1 : 2))
            let text = id == 0 ? "harbor and a long line of other words that make it match worse" : "harbor \(id)"
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: id + 1)
        }
        try await library.sealChunk(id: 1, frameCount: 700, byteCount: 1)
        for limit in [1, 20] {
            let found = try await library.search(SearchQuery(text: "harbor"), limit: limit, hiding: Self.apps).map(\.date)
            #expect(found == [date(5)])
        }
    }

    // MARK: People

    /// Messages calls the person Ana. The excluded app knows the same address as Project Finch
    /// and had a call with it.
    @Test(.timeLimit(.minutes(1))) func anExcludedAppGivesNoNameOrCallOfAPerson() async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        _ = try await library.insert(window(1, "com.example.Editor", from: 0, to: 100, device: device))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.setReading(
            TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "notes on Project Finch")]), forFrame: 1
        )
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        func interaction(_ app: String, name: String, type: String = "INSendMessageIntent") -> InteractionValue {
            InteractionValue(type: type, bundleID: app, direction: "received", entities: [
                InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "ana@example.com", name: name, handleType: "email"),
            ])
        }
        for (seconds, app, name) in [(200.0, "com.apple.MobileSMS", "Ana"), (210.0, "maccatalyst.COM.example.vault", "Project Finch")] {
            try await library.insert(EventRecord(
                kind: SpanRecord.interactionKind, deviceID: device, date: date(seconds), identifier: name,
                value: StateReading.encoded(interaction(app, name: name)), source: "test"
            ))
        }
        _ = try await library.insert(SpanRecord(
            kind: SpanRecord.interactionKind, deviceID: device, startDate: date(20), endDate: date(30), resolution: 0, identifier: "call",
            value: StateReading.encoded(interaction(Self.vault, name: "Project Finch", type: "INStartCallIntent")), source: "test"
        ))
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(22), endDate: date(24), text: "harbor")], forSound: sound.id, deviceID: device)

        let ana: [String: JSONValue] = ["people": ["ana@example.com"]]
        func results(_ tools: AgentTools, _ arguments: [String: JSONValue]) async throws -> [JSONValue] {
            try #require(try await tools.search(arguments)["results"]?.array)
        }
        let open = tools(library, excluding: []), closed = tools(library, excluding: [Self.vault])
        #expect(try await results(open, ana.merging(["query": "harbor"]) { $1 }).map { $0["time"]?.string } == [AgentTools.format(date(22))])
        #expect(try await results(open, ana).contains { $0["nameMatch"]?["name"] == "Project Finch" })
        #expect(try await results(closed, ana.merging(["query": "harbor"]) { $1 }).isEmpty)
        let found = try await results(closed, ana)
        #expect(found.compactMap { $0["interaction"]?["bundleID"]?.string } == ["com.apple.MobileSMS"])
        #expect(found.allSatisfy { $0["nameMatch"] == nil })
    }

    /// The identifier that the library gives a call holds the time it began, also once the
    /// record of the call begins later.
    @Test(.timeLimit(.minutes(1))) func theIdentifierOfACallOrAMessageIsNotGiven() async throws {
        let (library, device) = try await makeLibrary()
        let value = StateReading.encoded(InteractionValue(type: "INStartCallIntent", bundleID: "com.example.phone", direction: "received", entities: []))
        _ = try await library.insert(SpanRecord(
            kind: SpanRecord.interactionKind, deviceID: device, startDate: date(20), endDate: date(30), resolution: 0, identifier: "content:44:800000000",
            value: value, source: "test"
        ))
        try await library.insert(EventRecord(
            kind: SpanRecord.interactionKind, deviceID: device, date: date(40), identifier: "content:45:800000000", value: value, source: "test"
        ))
        _ = try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: date(20), endDate: date(30), resolution: 0, identifier: "player",
            value: StateReading.encoded(NowPlayingValue(bundleID: "com.example.player", title: "harbor")), source: "test"
        ))
        let answer = await tools(library, excluding: []).call("timeline", arguments: [
            "from": .string(LibraryLink.format(date(0))), "to": .string(LibraryLink.format(date(60))), "include": ["states", "events"],
        ])
        let text = try #require(answer["content"]?.array?.first?["text"]?.string)
        #expect(text.contains("INStartCallIntent") && text.contains("player"))
        #expect(!text.contains("content:"))
    }

    /// A name is shared when someone else has it too. An excluded app's record of it says nothing.
    @Test(.timeLimit(.minutes(1))) func anExcludedAppDoesNotMakeANameShared() async throws {
        let (library, device) = try await makeLibrary()
        for (seconds, app, address) in [(200.0, "com.apple.MobileSMS", "ana@example.com"), (210.0, Self.vault, "other@example.com")] {
            let value = InteractionValue(type: "INSendMessageIntent", bundleID: app, direction: "received", entities: [
                InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: address, name: "Ana", handleType: "email"),
            ])
            try await library.insert(EventRecord(
                kind: SpanRecord.interactionKind, deviceID: device, date: date(seconds), identifier: address, value: StateReading.encoded(value), source: "test"
            ))
        }
        let ana = SearchPerson(handles: [PersonHandle(identifier: "ana@example.com", app: nil)], name: nil)
        #expect(try await library.names(of: ana, own: []) == [PersonName(name: "Ana", isShared: true)])
        #expect(try await asAgent(library) { library in try library.names(of: ana, own: []) } == [PersonName(name: "Ana", isShared: false)])
    }
}
