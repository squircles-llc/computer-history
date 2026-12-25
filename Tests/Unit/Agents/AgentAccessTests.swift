import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import App

/// Agents' access to the library: links that name what it holds, the search's period, the
/// protocol, the tools, and the socket the app answers on.
@Suite(.temporaryFolder)
struct AgentAccessTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A library with one sealed chunk, ready for frames.
    private func makeLibrary() async throws -> (library: Library, location: LibraryLocation) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentAccessTests-\(UUID().uuidString)"))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        return (library, location)
    }

    /// Records one frame in a window of its own, `minutes` after the start, with `text` read in it.
    @discardableResult
    private func record(
        _ id: Int64, in library: Library, minutes: Double, app: String = "editor", title: String? = nil, url: String? = nil,
        text: String
    ) async throws -> Date {
        let date = start.addingTimeInterval(minutes * 60)
        try await library.insert(frontWindow(
            id: id, bundleID: app, appName: app.capitalized, windowTitle: title, url: url, displayID: 1, startDate: date, endDate: date.addingTimeInterval(1)
        ))
        try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: id)
        return date
    }

    private func tools(
        _ library: Library, _ location: LibraryLocation, excluding excluded: Set<String> = [], spelling: SearchSpelling = .none
    ) -> AgentTools {
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        return AgentTools(
            library: library, spelling: spelling, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }),
            semanticIndex: nil, pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links"
        )
    }

    /// The JSON of a tool's text answer.
    private func answer(_ result: [String: JSONValue]) throws -> JSONValue {
        #expect(try AnswerForm.faults(of: result) == [])
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    @Test(.timeLimit(.minutes(1))) func searchExplainsCorrectionsAndCanKeepTheTypedWords() async throws {
        let (library, location) = try await makeLibrary()
        let passage = String(repeating: "coast ", count: 90) + "lighthouse"
        try await record(1, in: library, minutes: 0, text: passage)
        let spelling = SearchSpelling { word in
            #expect(word == "lytehows")
            return .init(correction: "lighthouse")
        }
        let agent = tools(library, location, spelling: spelling)
        let answer = try answer(await agent.call("search", arguments: ["query": "lytehows"]))
        #expect(answer["correction"] == [
            "typed": "lytehows", "added": "lighthouse",
            "reason": "One or more words were not found as typed, so the first results are for the added words.",
        ])
        let result = try #require(answer["results"]?.array?.first)
        #expect(result["passage"]?["text"]?.string?.contains("lighthouse") == true)
        let original = try await agent.search(["query": "lytehows", "asTyped": true])
        #expect(original["correction"] == nil)
        #expect(original["results"]?.array == [])
        let held = try await agent.search(["query": "lightho"])
        #expect(held["correction"] == nil)
        #expect(held["results"] == answer["results"])
        let search = try #require(AgentTools.definitions.first { $0["name"] == "search" })
        #expect(search["inputSchema"]?["properties"]?["asTyped"]?["type"] == "boolean")
        #expect(search["description"]?.string?.contains("asTyped") == true)
    }

    @Test(.timeLimit(.minutes(1))) func correctedResultsLeadTheRemainingTypedResultsWithinOneLimit() async throws {
        let (library, location) = try await makeLibrary()
        let shared = try await record(1, in: library, minutes: 0, text: "cat report")
        try await record(2, in: library, minutes: 10, text: "cut report")
        try await record(3, in: library, minutes: 20, text: "cost report")
        try await record(4, in: library, minutes: 30, text: "annual report")
        let spelling = SearchSpelling { word in word == "cot" ? .init(correction: "cat") : nil }
        let agent = tools(library, location, spelling: spelling)
        let typed = try await agent.search(["query": "cot report", "asTyped": true])
        let original = try #require(typed["results"]?.array)
        #expect(typed["correction"] == nil)
        #expect(original.count == 4)
        let corrected = try await agent.search(["query": "cat report"])
        let first = try #require(corrected["results"]?.array)
        #expect(first.compactMap { $0["time"]?.string } == [AgentTools.format(shared)])
        let rest = original.filter { $0["time"]?.string != AgentTools.format(shared) }
        #expect(rest.count == 3)
        let both = try await agent.search(["query": "cot report"])
        #expect(both["correction"]?["added"] == "cat report")
        #expect(both["results"]?.array == first + rest)
        let limited = try await agent.search(["query": "cot report", "limit": 3])
        #expect(limited["results"]?.array == first + rest.prefix(2))
        // The answer says when the limit left out more, and only then.
        #expect(limited["cut"]?.string?.contains("limit of 3") == true)
        #expect(both["cut"] == nil)
        #expect(try await agent.search(["query": "cot report", "limit": 4])["cut"] == nil)
    }

    /// An answer that is cut by its size counts what the search found, and says when there is more.
    @Test(.timeLimit(.minutes(1))) func anAnswerCutByItsSizeSaysHowManyMoreThereAre() async throws {
        let (library, location) = try await makeLibrary()
        for index in 1...40 {
            let title = "\(index) " + String(repeating: "a long title \(index) ", count: 250)
            try await record(Int64(index), in: library, minutes: Double(index) * 10, title: title, text: "harbor " + String(repeating: "x", count: index))
        }
        let agent = tools(library, location)
        for (limit, begins) in [(30, "At least "), (100, "")] {
            let answer = try await agent.search(["query": "harbor", "limit": .integer(Int64(limit))])
            let given = try #require(answer["results"]?.array).count
            #expect(given > 0 && given < 30)
            #expect(answer["cut"]?.string?.hasPrefix("\(begins)\(min(limit, 40) - given) more results did not fit") == true, "\(answer["cut"]?.string ?? "")")
        }
    }

    /// Neither the spelling that prevents a correction nor one that justifies
    /// it can come from an app hidden from this agent.
    @Test(.timeLimit(.minutes(1))) func spellingOnlyUsesWordsTheAgentCanRead() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, text: "harbor")
        try await record(2, in: library, minutes: 10, app: "private", text: "harrbr harbour")
        let spelling = SearchSpelling { _ in .init(correction: "harbour", guesses: ["harbor"]) }
        let agent = tools(library, location, excluding: ["private"], spelling: spelling)
        let answer = try await agent.search(["query": "harrbr"])
        #expect(answer["correction"]?["added"] == "harbor")
        #expect(answer["results"]?.array?.first?["bundleID"] == "editor")
    }

    // MARK: Links

    @Test func eachLinkReadsBackAsItWasWritten() throws {
        let links: [LibraryLink] = [
            .moment(Date(timeIntervalSince1970: 1_765_000_000.25)),
            .span(UUID()),
            .passage(Data((0..<16).map { UInt8($0 * 15) })),
            .app(bundleID: "com.apple.Safari"),
            .site(host: "example.com"),
            .page(address: "https://example.com/a path/?q=1&r=ü#part"),
            .file(path: "/Users/someone/Documents/Plan, final.pages"),
        ]
        for link in links {
            let url = link.url(scheme: "test-links")
            #expect(url.scheme == "test-links")
            #expect(LibraryLink(url: url, scheme: "test-links") == link)
            // Another build's links are not this build's.
            #expect(LibraryLink(url: url, scheme: "other-links") == nil)
        }
        #expect(LibraryLink.span(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!).url(scheme: "x").absoluteString
            == "x://span/6f9619ff-8b86-d011-b42d-00c04fc964ff")
        #expect(LibraryLink(url: URL(string: "test-links://span/not-a-uuid")!, scheme: "test-links") == nil)
        #expect(LibraryLink(url: URL(string: "test-links://passage/abcd")!, scheme: "test-links") == nil)
        #expect(LibraryLink(url: URL(string: "test-links://thing/1")!, scheme: "test-links") == nil)
    }

    /// A frame's moment is its time to the millisecond, rounded up, so that the frame shown
    /// at the link's time is that frame and not the one before.
    @Test func aFramesMomentIsNotBeforeTheFrame() throws {
        let date = Date(timeIntervalSince1970: 1_765_000_000.123_4)
        guard case .moment(let moment) = LibraryLink.moment(of: date) else { Issue.record("Not a moment"); return }
        #expect(moment >= date)
        #expect(moment.timeIntervalSince(date) < 0.001)
        #expect(LibraryLink.format(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        // A link's time is written and read back to the same millisecond.
        #expect(LibraryLink.format(Date(timeIntervalSince1970: 1_796_855_903.862)) == "2026-12-09T22:38:23.862Z")
        let frame = Date(timeIntervalSince1970: 1_796_855_903.861_5)
        let link = LibraryLink.moment(of: frame).url(scheme: "test-links")
        guard case .moment(let read) = LibraryLink(url: link, scheme: "test-links") else { Issue.record("Not a moment"); return }
        #expect(read >= frame)
        #expect(LibraryLink.date(from: "2026-12-10T14:03:22.512+01:00") == Date(timeIntervalSince1970: 1_796_907_802.512))
        #expect(LibraryLink.date(from: "2026-12-10T13:03:22Z") == Date(timeIntervalSince1970: 1_796_907_802))
        let day = try #require(LibraryLink.date(from: "2026-12-10", timeZone: TimeZone(identifier: "America/Los_Angeles")!))
        #expect(day == Date(timeIntervalSince1970: 1_796_860_800 + 8 * 3600))
        let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
        #expect(LibraryLink.date(from: "2026-12-10T14:03:22", timeZone: losAngeles) == Date(timeIntervalSince1970: 1_796_907_802 + 9 * 3600))
        #expect(LibraryLink.date(from: "2026-12-10T14:03:22.5", timeZone: losAngeles) == Date(timeIntervalSince1970: 1_796_907_802.5 + 9 * 3600))
        // Only a whole time is read: not a time cut short, nor one with more after it.
        #expect(LibraryLink.date(from: "2026-12-10T14:03") == nil)
        #expect(LibraryLink.date(from: "2026-12-10T13:03:22Zmore") == nil)
        #expect(LibraryLink.date(from: "2026-12-10 14:03:22") == nil)
    }

    /// A library from before the index of sound uses by process gets it, and an agent's
    /// statements, which name it, run on it.
    @Test(.timeLimit(.minutes(1))) func aLibraryGainsTheIndexOfSoundUsesByProcess() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentAccessTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "deletionRequests", device: .current)
            try database.execute("INSERT INTO device (identifier, model) VALUES ('OLD', 'Test1,1')")
            for (start, process) in [(0.0, "com.example.vault"), (10, "com.example.player")] {
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    VALUES ('audioInputInUse', 1, ?, ?, 0, ?, '{}', 'test', ?)
                    """, start, start + 5, process, UUID()
                )
            }
            #expect(try database.query("SELECT name FROM sqlite_schema WHERE name = 'span_soundUse'") { $0.text(0) }.isEmpty)
            try Library.migrate(database, at: location, through: "soundUsesByProcess", device: .current)
            let plan = try database.query(
                "EXPLAIN QUERY PLAN SELECT id FROM span WHERE kind IN ('audioInputInUse', 'audioOutputInUse') AND identifier = 'com.example.vault'"
            ) { $0.text(3) }
            #expect(plan.contains { $0.contains("span_soundUse") })
            #expect(try database.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
        }
        let library = try Library(location: location)
        let counted = try await Library.$hiddenApps.withValue(ExcludedApps(["com.example.vault"])) {
            try await library.gatherPermittedTimes()
            return try await library.read { library in try library.testDatabase().query("SELECT COUNT(*) FROM span") { $0.integer(0) } }
        }
        // The use by the excluded app's process is hidden.
        #expect(counted == [1])
        try await library.close()
    }

    /// Spans stored before spans had UUIDs get one each when the library is opened, and a
    /// span's UUID finds it.
    @Test(.timeLimit(.minutes(1))) func spansStoredBeforeGetUUIDsOfTheirOwn() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentAccessTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "pictureProvenance", device: .current)
            try database.execute("INSERT INTO device (identifier, model) VALUES ('OLD', 'Test1,1')")
            for start in 0..<3 {
                try database.run(
                    "INSERT INTO span (kind, deviceID, startDate, endDate, resolution, value, source) VALUES ('noInput', 1, ?, ?, 0, '{}', 'test')",
                    Double(start), Double(start + 1)
                )
            }
        }
        let library = try Library(location: location)
        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        #expect(spans.count == 3)
        #expect(Set(spans.map(\.uuid)).count == 3)
        for span in spans { #expect(try await library.span(uuid: span.uuid)?.id == span.id) }
        #expect(try await library.span(uuid: UUID()) == nil)

        let added = SpanRecord(
            kind: "noInput", deviceID: 1, startDate: Date(timeIntervalSince1970: 10), endDate: nil, resolution: 0, identifier: nil,
            value: "{}", source: "test"
        )
        let id = try await library.insert(added)
        #expect(try await library.span(uuid: added.uuid)?.id == id)
    }

    /// Each link goes to the moment search would show for what it names.
    @Test(.timeLimit(.minutes(1))) func linksLeadToTheirMoments() async throws {
        let (library, _) = try await makeLibrary()
        let first = try await record(1, in: library, minutes: 0, app: "browser", url: "https://example.com/one", text: "quarterly budget")
        let second = try await record(2, in: library, minutes: 10, app: "editor", title: "Plan", text: "quarterly budget")
        let third = try await record(3, in: library, minutes: 20, app: "browser", url: "https://other.org/", text: "lunch")

        #expect(try await library.date(of: .moment(first)) == first)
        #expect(try await library.date(of: .app(bundleID: "browser")) == third)
        #expect(try await library.date(of: .site(host: "example.com")) == first)
        #expect(try await library.date(of: .page(address: "https://other.org/")) == third)
        #expect(try await library.date(of: .app(bundleID: "unknown")) == nil)
        // A passage's moment is the last one it was there.
        let hash = TextReading.Passage(part: .frontWindow, text: "quarterly budget").hash
        #expect(try await library.date(of: .passage(hash)) == second)
        let passage = try #require(try await library.passage(hash: hash))
        #expect(passage.text == "quarterly budget")
        #expect(passage.firstDate == first)
        #expect(passage.lastDate == second)
        // A window's span leads to its last frame.
        let span = try #require(try await library.spans(from: second, to: second, kinds: [SpanRecord.windowKind]).first { $0.id == 2 })
        #expect(try await library.date(of: .span(span.uuid)) == second)
        #expect(try await library.date(of: .span(UUID())) == nil)
        let other = SpanRecord(
            kind: "test", deviceID: span.deviceID, startDate: second, endDate: third, resolution: 0,
            identifier: nil, value: "{}", source: "test"
        )
        try await library.insert(other)
        let date = try #require(try await library.date(of: .span(other.uuid)))
        #expect(date < third)
        #expect(try await library.moment(at: date).spans.contains { $0.uuid == other.uuid })
    }

    private func addExcludedWindow(in library: Library, from first: Date, to last: Date) async throws {
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let value = WindowValue(
            bundleID: "Private", applicationName: "Private", title: nil, url: nil, displayID: 1, frame: nil, isFront: false
        )
        try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: first, endDate: last, resolution: 0, identifier: nil,
            value: StateReading.encoded(value), source: "test"
        ))
    }

    @Test(.timeLimit(.minutes(1))) func anAppSearchKeepsTheLastClearPictureOfTheWindow() async throws {
        let (library, location) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Draft", url: nil,
            displayID: 1, startDate: start, endDate: start + 4
        ))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: start + 2, chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        try await addExcludedWindow(in: library, from: start + 1, to: start + 4)
        let search = tools(library, location, excluding: ["private"])
        let matches = try await search.search(["apps": ["editor"], "limit": 1])
        #expect(matches["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(start)])
        let page = try await search.search(["from": .string(LibraryLink.format(start)), "limit": 1])
        #expect(page["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(start)])
        let hidden = try await search.search(["apps": ["editor"], "from": .string(LibraryLink.format(start + 1))])
        #expect(hidden["results"]?.array?.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1))) func titlesAndWindowTextKeepTheirLastPermittedPicture() async throws {
        let (library, location) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: "https://example.org/page",
            displayID: 1, startDate: start, endDate: start + 8
        ))
        for id in 1...2 {
            try await library.insert(FrameRecord(id: Int64(id), date: start + Double(2 * id), chunkID: 1, chunkIndex: id, windowSpanID: 1))
        }
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: start + 1, endDate: start + 8, resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "editor", elementCount: 1)), source: "test"
        ), text: TextReading(windowLines: ["Hawfinch"]))
        let search = tools(library, location, excluding: ["private"])
        func times(_ words: String) async throws -> [String]? {
            let results = try await search.search(["query": .string(words), "apps": ["editor"], "sites": ["example.org"]])
            return results["results"]?.array?.compactMap { $0["time"]?.string }
        }
        let hidden = tools(library, location, excluding: ["editor"])
        for term in ["osprey", "hawfinch"] {
            let matches = try await hidden.search(["query": .string(term)])
            #expect(matches["results"]?.array?.isEmpty == true)
        }
        try await addExcludedWindow(in: library, from: start, to: start + 1)
        #expect(try await times("osprey") == [AgentTools.format(start + 4)])
        try await addExcludedWindow(in: library, from: start + 4, to: start + 6)
        #expect(try await times("osprey") == [AgentTools.format(start + 2)])
        #expect(try await times("osprey hawfinch") == [AgentTools.format(start + 2)])
        try await addExcludedWindow(in: library, from: start + 2, to: start + 4)
        // With no picture that may be given, the title and the text under it are the editor's
        // own, from when each began, whatever was beside the window.
        #expect(try await Set(#require(times("osprey"))) == [AgentTools.format(start), AgentTools.format(start + 1)])
        #expect(try await times("hawfinch") == [AgentTools.format(start + 1)])
        let row = try #require(try await search.search(["query": "hawfinch"])["results"]?.array?.first)
        #expect(row["bundleID"]?.string == "editor")
        let opened = try answer(await search.call("moment", arguments: ["link": try #require(row["moment"])]))
        #expect(opened["time"]?.string == AgentTools.format(start + 1))
        #expect(opened["screens"]?.array?.first?["time"] == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aBlockedTitleCannotHideAnEarlierInsertWithALaterDate() async throws {
        let (library, location) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil,
            displayID: 1, startDate: start, endDate: start + 8
        ))
        try await library.insert(FrameRecord(id: 1, date: start + 6, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: start + 4, chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        try await addExcludedWindow(in: library, from: start + 4, to: start + 6)
        let matches = try await tools(library, location, excluding: ["private"]).search(["query": "osprey"])
        #expect(matches["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(start + 6)])
    }

    @Test(.timeLimit(.minutes(1))) func aTitleCanReturnToAnEarlierVisitInsideThePeriod() async throws {
        let (library, location) = try await makeLibrary()
        for id in 1...2 {
            let date = start + TimeInterval(id * 10)
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil,
                displayID: 1, startDate: date, endDate: date + 4
            ))
            try await library.insert(FrameRecord(id: Int64(id), date: date + 2, chunkID: 1, chunkIndex: id, windowSpanID: Int64(id)))
        }
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        for offset in [11.0, 21] {
            try await library.insert(SpanRecord(
                kind: WindowContentSource.kind, deviceID: device, startDate: start + offset, endDate: start + offset + 3,
                resolution: 0, identifier: nil, value: StateReading.encoded(WindowContentValue(bundleID: "editor", elementCount: 1)), source: "test"
            ), text: TextReading(windowLines: ["Hawfinch"]))
        }
        try await addExcludedWindow(in: library, from: start + 22, to: start + 24)
        let search = tools(library, location, excluding: ["private"])
        let both = try await search.search(["query": "osprey", "from": .string(LibraryLink.format(start + 12))])
        #expect(both["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(start + 12)])
        let text = try await search.search(["query": "hawfinch"])
        #expect(text["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(start + 12)])
        let later = try await search.search(["query": "osprey", "from": .string(LibraryLink.format(start + 13))])
        // The later visit has only a hidden picture: its title and its text are given without one.
        let times = try #require(later["results"]?.array).map { $0["time"]?.string }
        #expect(Set(times) == [AgentTools.format(start + 20), AgentTools.format(start + 21)])
        #expect(later["results"]?.array?.contains { $0["app"] != nil } == false)
    }

    /// - Parameter withEditor: Whether the editor, whose window the attached picture shows, is recorded.
    private func recordWindowText(overAttachedPicture attached: Bool, withEditor: Bool = true, in library: Library) async throws {
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        if attached, withEditor {
            try await library.insert(frontWindow(
                id: 1, bundleID: "editor", appName: "Editor", windowTitle: nil, url: nil,
                displayID: 1, startDate: start, endDate: start + 1
            ))
        }
        // A window stays in front on the same display while the text is read, so the picture still shows then.
        try await library.insert(frontWindow(
            id: 2, bundleID: "viewer", appName: "Viewer", windowTitle: nil, url: nil,
            displayID: 1, startDate: start + 1, endDate: start + 3
        ))
        if !attached || withEditor {
            try await library.insert(FrameRecord(id: 1, date: start + 1, chunkID: 1, chunkIndex: 0, windowSpanID: attached ? 1 : nil))
        }
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: start + 2, endDate: start + 4, resolution: 0,
            identifier: nil, value: StateReading.encoded(WindowContentValue(bundleID: "reader", elementCount: 1)), source: "test"
        ), text: TextReading(windowLines: ["Hawfinch"]))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func windowTextIsDatedWhenReadOverAStill(_ attached: Bool) async throws {
        let (library, location) = try await makeLibrary()
        try await recordWindowText(overAttachedPicture: attached, in: library)
        let agent = tools(library, location)
        let query: [String: JSONValue] = ["query": "hawfinch"]
        let initial = try await agent.search(query)
        let row = try #require(initial["results"]?.array?.first)
        let link = try #require(row["passage"]?["link"])
        let observed = AgentTools.format(start + 2)
        #expect(row["time"]?.string == observed)
        let moment = try #require(row["moment"])
        let direct = try answer(await agent.call("moment", arguments: ["link": moment]))
        #expect(direct["time"]?.string == observed)
        #expect(direct["screens"]?.array?.first?["time"]?.string == AgentTools.format(start + 1))
        for restricted in [false, true] {
            agent.exclusions.set(restricted ? ["private"] : [])
            let opened = try answer(await agent.call("moment", arguments: ["link": link]))
            #expect(opened["time"]?.string == observed)
            #expect(opened["moment"] == row["moment"])
            #expect(opened["passage"]?["first"]?.string == observed)
            #expect(opened["passage"]?["last"]?.string == observed)
            #expect(opened["screens"]?.array?.first?["time"]?.string == AgentTools.format(start + 1))
            #expect(opened["windowText"]?["passages"]?.array?.first?["text"]?.string == "Hawfinch")
            #expect(opened["windowText"]?["source"] == "app")
            for (lo, hi, found) in [(1, 1, false), (1, 2, true), (2, 2, true), (2, 3, true), (3, 3, false), (4, 4, false)] {
                let results = try await agent.search([
                    "query": "hawfinch", "from": .string(LibraryLink.format(start + Double(lo))),
                    "to": .string(LibraryLink.format(start + Double(hi)))
                ])
                #expect(results["results"]?.array?.compactMap { $0["time"]?.string } == (found ? [observed] : []))
            }
        }
        try await library.insert(FrameRecord(id: 2, date: start + 3, chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        let later = try answer(await agent.call("moment", arguments: ["link": link]))
        #expect(later["passage"]?["first"]?.string == observed)
        #expect(later["passage"]?["last"]?.string == AgentTools.format(start + 3))
        #expect(later["screens"]?.array?.first?["time"]?.string == AgentTools.format(start + 3))
        for instant in [start + 2, start + 3] {
            let time = JSONValue.string(LibraryLink.format(instant))
            let hits = try await agent.search(["query": "hawfinch", "from": time, "to": time])
            #expect(hits["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(instant)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aPlayOverAnEarlierStillStartsWhenItWasReported() async throws {
        let (library, _) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(FrameRecord(id: 1, date: start + 1, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        let play = NowPlayingValue(bundleID: "player", title: "Hawfinch", artist: "Singer", album: "Album")
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: start + 2, endDate: start + 4,
            resolution: 0, identifier: "1", value: StateReading.encoded(play), source: NowPlayingSource.Method.helper.rawValue
        ))
        let results = try await library.search(SearchQuery(text: "hawfinch"))
        #expect(results.map(\.date) == [start + 2])
        // Nothing says that the screen was still recorded then.
        #expect(results.compactMap(\.frame?.date) == [])
    }

    private func recordDisplaySwitch(in library: Library, picture: Double, display: UInt32 = 2, withEditor: Bool = true) async throws {
        try await recordWindowText(overAttachedPicture: true, withEditor: withEditor, in: library)
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 2, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 2, date: start + picture, chunkID: 2, chunkIndex: 0, windowSpanID: nil))
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        try await library.insert(frontWindow(
            id: 10, bundleID: "other", appName: "Other", windowTitle: nil, url: nil, displayID: display,
            startDate: start + 3, endDate: start + 5
        ))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [0.0, 2.0, 2.5, 3.0, 3.5, 4.0])
    func aMatchReopensOnTheDisplayActiveAtItsTime(_ picture: Double) async throws {
        let (library, location) = try await makeLibrary()
        try await recordDisplaySwitch(in: library, picture: picture)
        if picture == 3 {
            // The later insertion at the same instant is on the inactive display.
            try await library.insert(FrameRecord(id: 3, date: start + 3, chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        }
        // The reading lasts from 2 up to 4. Display 2 takes focus at 3.
        // A picture stamped at the instant of the reading is the one that instant opens on.
        let second = picture == 2 || (3.0..<4.0).contains(picture)
        let expectedTime = start + (second ? picture : 2)
        let expectedFrame: Int64 = second ? 2 : 1
        let result = try #require(try await library.search(SearchQuery(text: "hawfinch")).first)
        #expect(result.frame?.id == expectedFrame)
        #expect(result.date == expectedTime)
        let reopened = try await library.moment(at: result.date).frame?.reference
        #expect(reopened?.id == result.frame?.id)

        try await library.addMarker(at: expectedTime)
        let marked = try await library.search(SearchQuery(text: "hawfinch", isLimitedToMarked: true))
        #expect(marked.map(\.date) == [expectedTime])
        // A marker shows the active display, as the timeline does at its time.
        #expect(marked.compactMap(\.frame?.id) == [picture == 2 ? 1 : expectedFrame])

        let agent = tools(library, location)
        let query: [String: JSONValue] = ["query": "hawfinch"]
        let hits = try await agent.search(query)
        let hit = try #require(hits["results"]?.array?.first)
        let passage = try #require(hit["passage"]?["link"])
        let time = try #require(hit["moment"])
        for link in [time, passage] {
            let opened = try answer(await agent.call("moment", arguments: ["link": link]))
            #expect(opened["time"]?.string == AgentTools.format(expectedTime))
            #expect(opened["screens"]?.array?.first?["time"]?.string == AgentTools.format(start + (second ? picture : 1)))
            #expect(opened["windowText"]?["passages"]?.array?.first?["text"]?.string == "Hawfinch")
        }
        let firstOnly = try await agent.search([
            "query": "hawfinch", "from": .string(LibraryLink.format(start + 2.5)), "to": .string(LibraryLink.format(start + 2.5))
        ])
        #expect(firstOnly["results"]?.array == [])

        agent.exclusions.set(["reader"])
        #expect(try await agent.search(query)["results"]?.array == [])
        #expect(await agent.call("moment", arguments: ["link": passage])["isError"] == true)
        agent.exclusions.set(["editor"])
        guard picture > 0 else {
            // The editor was on screen on the one display as the picture of the other was taken.
            // The text is the reader's own.
            let result = try #require(try await agent.search(query)["results"]?.array?.first)
            #expect(result["bundleID"]?.string == "reader" && result["app"] == nil)
            let opened = try answer(await agent.call("moment", arguments: ["link": passage]))
            #expect(opened["screens"]?.array?.first?["time"] == nil)
            #expect(opened["windowText"]?["passages"]?.array?.first?["text"]?.string == "Hawfinch")
            return
        }
        // As where the editor was never recorded.
        let (without, sameLocation) = try await makeLibrary()
        try await recordDisplaySwitch(in: without, picture: picture, withEditor: false)
        if picture == 3 { try await without.insert(FrameRecord(id: 3, date: start + 3, chunkID: 1, chunkIndex: 1, windowSpanID: nil)) }
        try await without.addMarker(at: expectedTime)
        let reference = tools(without, sameLocation)
        #expect(try await agent.search(query) == reference.search(query))
        let opened = await agent.call("moment", arguments: ["link": passage]), expected = await reference.call("moment", arguments: ["link": passage])
        #expect(opened["isError"] == expected["isError"])
        if opened["isError"] == false {
            let opened = try answer(opened), expected = try answer(expected)
            for key in ["time", "screen", "windowText"] { #expect(opened[key] == expected[key]) }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aChangeOfDisplayKeepsTheLatestActivePicture(_ back: Bool) async throws {
        let (library, _) = try await makeLibrary()
        try await recordDisplaySwitch(in: library, picture: 2.5)
        try await library.insert(FrameRecord(id: 3, date: start + 2.75, chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        if back {
            try await library.insert(FrameRecord(id: 4, date: start + 3.25, chunkID: 2, chunkIndex: 1, windowSpanID: nil))
            try await library.insert(frontWindow(
                id: 11, bundleID: "return", appName: "Return", windowTitle: nil, url: nil, displayID: 1,
                startDate: start + 3.5, endDate: start + 3.625
            ))
            try await library.insert(frontWindow(
                id: 12, bundleID: "again", appName: "Again", windowTitle: nil, url: nil, displayID: 1,
                startDate: start + 3.625, endDate: start + 5
            ))
            try await library.insert(FrameRecord(id: 5, date: start + 3.75, chunkID: 2, chunkIndex: 2, windowSpanID: nil))
        }
        try await addExcludedWindow(in: library, from: start + 2.5, to: start + 2.75)
        let query = SearchQuery(text: "hawfinch")
        let found = try #require(try await library.search(query, hiding: ["private"]).first)
        #expect(found.frame?.id == (back ? 4 : 3))
        #expect(found.date == start + (back ? 3.25 : 2.75))
        let reopened = try await library.frame(at: found.date)
        #expect(reopened?.id == found.frame?.id)
        try await addExcludedWindow(in: library, from: start + 3.25, to: start + 3.5)
        let earlier = try #require(try await library.search(query, hiding: ["private"]).first)
        #expect(earlier.frame?.id == 3)
        #expect(earlier.date == start + 2.75)
    }

    @Test(.timeLimit(.minutes(1))) func aReassignedDisplayUsesTheSameFallbackAsTheLink() async throws {
        let (library, _) = try await makeLibrary()
        // No recording has the display's new identifier.
        try await recordDisplaySwitch(in: library, picture: 3.25, display: 99)
        let found = try #require(try await library.search(SearchQuery(text: "hawfinch")).first)
        #expect(found.frame?.id == 2)
        #expect(found.date == start + 3.25)
        let reopened = try await library.frame(at: found.date)
        #expect(reopened?.id == found.frame?.id)
    }

    @Test(.timeLimit(.minutes(1))) func simultaneousPicturesWithoutAFrontWindowReopenOnTheSameDisplay() async throws {
        let (library, _) = try await makeLibrary()
        try await recordWindowText(overAttachedPicture: false, in: library)
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 2, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 2, date: start + 3, chunkID: 2, chunkIndex: 0, windowSpanID: nil))
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        try await library.insert(FrameRecord(id: 3, date: start + 3, chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        let found = try #require(try await library.search(SearchQuery(text: "hawfinch")).first)
        let reopened = try #require(try await library.frame(at: start + 3))
        #expect(found.date == start + 3)
        #expect(found.frame?.id == reopened.id)
    }

    @Test(.timeLimit(.minutes(1))) func aMarkerAndAReadingBreakTiesLikeTheTimeline() async throws {
        let (library, _) = try await makeLibrary()
        try await recordDisplaySwitch(in: library, picture: 3)
        let time = start + 3
        try await library.insert(frontWindow(
            id: 11, bundleID: "return", appName: "Return", windowTitle: nil, url: nil, displayID: 1,
            startDate: time, endDate: start + 5
        ))
        try await library.insert(FrameRecord(id: 3, date: time, chunkID: 1, chunkIndex: 1, windowSpanID: 11))
        try await library.insert(FrameRecord(id: 4, date: time, chunkID: 1, chunkIndex: 2, windowSpanID: 11))
        try await library.addMarker(at: time)
        #expect(try await library.frame(at: time)?.id == 4)
        for marked in [false, true] {
            let hits = try await library.search(SearchQuery(text: "hawfinch", isLimitedToMarked: marked))
            #expect(hits.map(\.date) == [time])
            #expect(hits.compactMap(\.frame?.id) == [4])
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [1.0, 2.0])
    func thePictureIsJudgedWhenItWasTakenAndTheTextByItsOwnApp(_ hidden: Double) async throws {
        let (library, location) = try await makeLibrary()
        try await recordWindowText(overAttachedPicture: false, in: library)
        let agent = tools(library, location)
        let query: [String: JSONValue] = ["query": "hawfinch"]
        let initial = try await agent.search(query)
        let link = try #require(initial["results"]?.array?.first?["passage"]?["link"])
        try await addExcludedWindow(in: library, from: start + hidden, to: start + hidden + 0.5)
        agent.exclusions.set(["private"])
        // The excluded window was there as the picture was taken, or only behind the window whose text was read.
        if hidden == 1 {
            let result = try #require(try await agent.search(query)["results"]?.array?.first)
            #expect(result["bundleID"]?.string == "reader" && result["app"] == nil)
            let opened = try answer(await agent.call("moment", arguments: ["link": link]))
            #expect(opened["screens"]?.array?.first?["time"] == nil)
            #expect(opened["windowText"]?["passages"]?.array?.first?["text"]?.string == "Hawfinch")
        } else {
            #expect(try await agent.search(query) == initial)
            let opened = try answer(await agent.call("moment", arguments: ["link": link]))
            #expect(opened["screens"]?.array?.first?["time"]?.string == AgentTools.format(start + 1))
            #expect(opened["windowText"]?["passages"]?.array?.first?["text"]?.string == "Hawfinch")
        }
        agent.exclusions.set(["reader"])
        #expect(try await agent.search(query)["results"]?.array == [])
        agent.exclusions.set([])
        #expect(try await agent.search(query) == initial)
    }

    @Test(.timeLimit(.minutes(1))) func anOlderStillIsCheckedAtTheTimeItWasTaken() async throws {
        let (library, location) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: nil, url: nil, displayID: 1, startDate: start, endDate: start + 10
        ))
        try await library.insert(FrameRecord(id: 1, date: start + 1, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Osprey")]), forFrame: 1)
        // The excluded window was behind the editor when the picture was taken, and closed before the moment asked for.
        try await addExcludedWindow(in: library, from: start, to: start + 2)
        let agent = tools(library, location, excluding: ["private"])
        let link = JSONValue.string(LibraryLink.format(start + 3))
        let opened = try answer(await agent.call("moment", arguments: ["link": link]))
        #expect(opened["screensNote"] == "No picture of the screen is held for this moment.")
        #expect(await agent.call("moment_image", arguments: ["link": link])["isError"] == true)
        agent.exclusions.set([])
        let clear = try answer(await agent.call("moment", arguments: ["link": link]))
        #expect(clear["screens"]?.array?.first?["time"]?.string == AgentTools.format(start + 1))
    }

    @Test(.timeLimit(.minutes(1))) func aPassageStartsAtItsFirstViewablePicture() async throws {
        let (library, location) = try await makeLibrary()
        // The earlier picture is in a movie that is still being written.
        try await library.insert(ChunkRecord(id: 3, relativePath: "3.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: start + 60, chunkID: 3, chunkIndex: 0, windowSpanID: nil))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Osprey")]), forFrame: 1)
        let shown = try await record(2, in: library, minutes: 2, text: "Osprey")
        let agent = tools(library, location)
        let hit = try #require(try await agent.search(["query": "osprey"])["results"]?.array?.first)
        let opened = try answer(await agent.call("moment", arguments: ["link": try #require(hit["passage"]?["link"])]))
        #expect(opened["passage"]?["first"]?.string == AgentTools.format(shown))
        #expect(opened["passage"]?["last"]?.string == AgentTools.format(shown))
    }

    @Test(.timeLimit(.minutes(1))) func aPassageLinkOfATitleEndsAtItsLastClearPicture() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, app: "private", text: "Osprey")
        let agent = tools(library, location)
        let original = try await agent.search(["query": "osprey"])
        let link = try #require(original["results"]?.array?.first?["passage"]?["link"])
        try await library.insert(frontWindow(
            id: 10, bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil,
            displayID: 1, startDate: start + 10, endDate: start + 18
        ))
        for offset in [10, 12, 14] {
            try await library.insert(FrameRecord(id: Int64(offset), date: start + Double(offset), chunkID: 1, chunkIndex: offset, windowSpanID: 10))
        }
        try await addExcludedWindow(in: library, from: start + 10, to: start + 11)
        agent.exclusions.set(["private"])
        let result = try answer(await agent.call("moment", arguments: ["link": link]))
        // The title is the editor's own, from when its window appeared, and the picture is judged apart.
        #expect(result["passage"]?["first"]?.string == AgentTools.format(start + 10))
        #expect(result["passage"]?["last"]?.string == AgentTools.format(start + 14))

        let before = try await agent.search(["query": "osprey", "to": .string(LibraryLink.format(start + 11))])
        #expect(before["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(start + 10)])
        let first = try await agent.search(["query": "osprey", "to": .string(LibraryLink.format(start + 12))])
        #expect(first["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(start + 12)])
        try await addExcludedWindow(in: library, from: start + 11, to: start + 12)
        try await addExcludedWindow(in: library, from: start + 14, to: start + 16)
        let only = try answer(await agent.call("moment", arguments: ["link": link]))
        #expect(only["passage"]?["first"]?.string == AgentTools.format(start + 10))
        #expect(only["passage"]?["last"]?.string == AgentTools.format(start + 12))
        try await addExcludedWindow(in: library, from: start + 12, to: start + 14)
        let bare = try answer(await agent.call("moment", arguments: ["link": link]))
        #expect(bare["passage"]?["last"]?.string == AgentTools.format(start + 10))
        #expect(bare["screens"]?.array?.first?["time"] == nil)
        agent.exclusions.set([])
        let restored = try answer(await agent.call("moment", arguments: ["link": link]))
        #expect(restored["passage"]?["first"]?.string == AgentTools.format(start))
        #expect(restored["passage"]?["last"]?.string == AgentTools.format(start + 14))
    }

    @Test(.timeLimit(.minutes(1))) func aTitleCountsFromItsFirstWindowAndAnyEarlierPicture() async throws {
        let (library, _) = try await makeLibrary()
        let hash = TextReading.Passage(part: .title, text: "Osprey").hash
        let apps: Set<String> = ["private"]
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for (id, time, movie) in [(1, 10, 2), (2, 20, 1), (3, 30, 1)] {
            let date = start + Double(time)
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil,
                displayID: 1, startDate: date, endDate: date + 8
            ))
            try await library.insert(FrameRecord(id: Int64(id), date: date + 2, chunkID: Int64(movie), chunkIndex: movie == 2 ? 0 : id, windowSpanID: Int64(id)))
        }
        try await addExcludedWindow(in: library, from: start + 10, to: start + 11)
        try await addExcludedWindow(in: library, from: start + 20, to: start + 28)
        let before = try #require(try await library.passage(hash: hash, hiding: apps))
        #expect(before.firstDate == start + 10)
        #expect(before.lastDate == start + 32)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        let after = try #require(try await library.passage(hash: hash, hiding: apps))
        #expect(after.firstDate == start + 10)
        #expect(after.lastDate == start + 32)
        try await library.insert(FrameRecord(id: 4, date: start + 11, chunkID: 1, chunkIndex: 4, windowSpanID: 1))
        #expect(try await library.passage(hash: hash, hiding: apps)?.firstDate == start + 10)
        try await library.insert(FrameRecord(id: 5, date: start + 5, chunkID: 1, chunkIndex: 5, windowSpanID: nil))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Osprey")]), forFrame: 5)
        #expect(try await library.passage(hash: hash, hiding: apps)?.firstDate == start + 5)
        try await addExcludedWindow(in: library, from: start + 5, to: start + 6)
        #expect(try await library.passage(hash: hash, hiding: apps)?.firstDate == start + 10)
        #expect(try await library.passage(hash: hash)?.firstDate == start + 5)

        // The title itself is an observation when the window first appeared.
        try await library.insert(frontWindow(
            id: 20, bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil,
            displayID: 1, startDate: start + 2, endDate: start + 4
        ))
        #expect(try await library.passage(hash: hash, hiding: apps)?.firstDate == start + 2)
    }

    @Test(.timeLimit(.minutes(1))) func aRestrictedPassageDatesRecognizedTextFromPlayablePictures() async throws {
        let (library, _) = try await makeLibrary()
        let apps: Set<String> = ["private"]
        let part = TextReading.Passage(part: .frontWindow, text: "Osprey")
        let reading = TextReading(source: .recognition, passages: [part])
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 2, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 2, chunkIndex: 0, windowSpanID: nil))
        try await library.setReading(reading, forFrame: 1)
        #expect(try await library.passage(hash: part.hash, hiding: apps)?.lastDate == nil)
        try await library.insert(FrameRecord(id: 2, date: start + 2, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.setReading(reading, forFrame: 2)
        // A movie still being written gives no date to either caller.
        #expect(try await library.passage(hash: part.hash)?.firstDate == start + 2)
        #expect(try await library.passage(hash: part.hash, hiding: apps)?.firstDate == start + 2)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        #expect(try await library.passage(hash: part.hash)?.firstDate == start)
        #expect(try await library.passage(hash: part.hash, hiding: apps)?.firstDate == start)
        try await addExcludedWindow(in: library, from: start, to: start + 2)
        #expect(try await library.passage(hash: part.hash, hiding: apps)?.firstDate == start + 2)
    }

    @Test(.timeLimit(.minutes(1))) func aTitleIsLastShownByAPictureThatMayBeGiven() async throws {
        let (library, _) = try await makeLibrary()
        let hash = TextReading.Passage(part: .title, text: "Osprey").hash
        let apps: Set<String> = ["private"]
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil,
            displayID: 1, startDate: start + 10, endDate: start + 18
        ))
        try await library.insert(FrameRecord(id: 1, date: start + 9, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        let visit = try #require(try await library.passage(hash: hash, hiding: apps))
        #expect(visit == (try await library.passage(hash: hash)))
        #expect(visit.lastDate == start + 10)
        try await addExcludedWindow(in: library, from: start + 8, to: start + 10)
        #expect(try await library.passage(hash: hash, hiding: apps)?.lastDate == start + 10)
    }

    @Test(.timeLimit(.minutes(1))) func bothDatesOfAPassageOmitPicturesWithAnExcludedWindowBehind() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, text: "Osprey")
        let clear = try await record(2, in: library, minutes: 1, text: "Osprey")
        let last = try await record(3, in: library, minutes: 2, text: "Osprey")
        for date in [start, last] {
            try await addExcludedWindow(in: library, from: date, to: date.addingTimeInterval(1))
        }
        let search = tools(library, location, excluding: ["private"])
        let result = try #require(try await search.search(["query": "osprey"])["results"]?.array?.first)
        #expect(result["time"]?.string == AgentTools.format(clear))
        let link = try #require(result["passage"]?["link"])
        let opened = try answer(await search.call("moment", arguments: ["link": link]))
        #expect(opened["passage"]?["first"]?.string == AgentTools.format(clear))
        #expect(opened["passage"]?["last"]?.string == AgentTools.format(clear))
    }

    @Test(.timeLimit(.minutes(1))) func bothDatesOfASpokenPassageCheckTheWholeSentence() async throws {
        let (library, location) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        func date(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: nil, url: nil, displayID: 1,
            startDate: start, endDate: date(20)
        ))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(5), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(20), byteCount: 1)
        let lines = [2.0, 6, 10, 14].map { HeardSpeech(startDate: date($0), endDate: date($0 + 2), text: "Osprey") }
        try await library.storeTestSpeech(lines, forSound: sound.id, deviceID: device)
        // The excluded app played in the middle of the first and last sentences. Its window
        // behind the others says nothing of them.
        for time in [3.0, 15] {
            try await library.insert(SpanRecord(
                kind: AudioStateSource.outputUseKind, deviceID: device, startDate: date(time), endDate: date(time + 0.5), resolution: 0,
                identifier: "1", value: #"{"bundleID":"Private"}"#, source: "test"
            ))
        }
        for time in [7.0, 11] { try await addExcludedWindow(in: library, from: date(time), to: date(time + 0.5)) }
        let search = tools(library, location, excluding: ["private"])
        let result = try #require(try await search.search(["query": "osprey"])["results"]?.array?.first)
        #expect(result["time"]?.string == AgentTools.format(date(10)))
        #expect(result["foundBy"] == "speech")
        #expect(result["playbackBundleID"] == nil)
        let link = try #require(result["passage"]?["link"])
        let opened = try answer(await search.call("moment", arguments: ["link": link]))
        #expect(opened["time"]?.string == AgentTools.format(date(10)))
        #expect(opened["passage"]?["first"]?.string == AgentTools.format(date(6)))
        #expect(opened["passage"]?["last"]?.string == AgentTools.format(date(10)))
        guard case .passage(let hash)? = link.string.flatMap(URL.init(string:)).flatMap({ LibraryLink(url: $0, scheme: "test-links") }) else {
            Issue.record("The link names no passage.")
            return
        }
        let passage = try #require(try await library.passage(hash: hash, hiding: ["private"]))
        #expect(passage.firstDate == date(6) && passage.lastDate == date(10))
    }

    // MARK: Search by period

    @Test(.timeLimit(.minutes(1))) func aSpeechLinkOpensItsTimeAndChecksTheWholeSentenceAndTheFrame() async throws {
        let (library, location) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Work", url: nil, displayID: 1,
            startDate: start, endDate: start.addingTimeInterval(120)
        ))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let first = start.addingTimeInterval(10.25), last = start.addingTimeInterval(16)
        let sound = try await library.beginSound(.microphone, at: first)
        try await library.endSound(id: sound.id, at: last, byteCount: 1)
        try await library.storeTestSpeech(
            [HeardSpeech(startDate: first, endDate: last, text: "Blue envelope")],
            forSound: sound.id, deviceID: device
        )
        let search = tools(library, location, excluding: ["private"])
        let arguments: [String: JSONValue] = ["query": "envelope"]
        let result = try #require(try await search.search(arguments)["results"]?.array?.first)
        #expect(result["time"]?.string == AgentTools.format(first))
        #expect(result["moment"]?.string == LibraryLink.moment(of: first).url(scheme: "test-links").absoluteString)
        let clipped = first.addingTimeInterval(1)
        let period = try await search.search(["query": "envelope", "from": .string(AgentTools.format(clipped))])
        #expect(period["results"]?.array?.first?["time"]?.string == AgentTools.format(clipped))
        let hidden = tools(library, location, excluding: ["editor"])
        // The window says nothing of who spoke, so the sentence is given, without its picture.
        let bare = try #require(try await hidden.search(arguments)["results"]?.array?.first)
        #expect(bare["time"]?.string == AgentTools.format(first))
        #expect(bare["app"] == nil && bare["bundleID"] == nil)
        // The private window opened and closed in the middle of the sentence, and that says
        // nothing of it. Then the private app played sound there.
        try await library.insert(frontWindow(
            id: 5, bundleID: "Private", appName: "Private", windowTitle: nil, url: nil, displayID: 1,
            startDate: first.addingTimeInterval(2), endDate: last.addingTimeInterval(-1)
        ))
        #expect(try await search.search(arguments)["results"]?.array?.count == 1)
        try await library.insert(SpanRecord(
            kind: AudioStateSource.outputUseKind, deviceID: device, startDate: first.addingTimeInterval(2), endDate: last.addingTimeInterval(-1),
            resolution: 0, identifier: "1", value: #"{"bundleID":"Private"}"#, source: "test"
        ))
        #expect(try await search.search(arguments)["results"]?.array == [])
        let tail = try await search.search(["query": "envelope", "from": .string(AgentTools.format(last.addingTimeInterval(-0.5)))])
        #expect(tail["results"]?.array == [])

        let earlier = start.addingTimeInterval(2)
        let prior = try await library.beginSound(.system, at: earlier)
        try await library.endSound(id: prior.id, at: first, byteCount: 1)
        try await library.storeTestSpeech(
            [HeardSpeech(startDate: earlier, endDate: first, text: "Blue envelope")],
            forSound: prior.id, deviceID: device
        )
        // The same words are heard again from the excluded app over a clear screen.
        let later = start.addingTimeInterval(20)
        let played = try await library.beginSound(.application("Private"), at: later)
        try await library.endSound(id: played.id, at: later.addingTimeInterval(2), byteCount: 1)
        try await library.storeTestSpeech(
            [HeardSpeech(startDate: later, endDate: later.addingTimeInterval(2), text: "Blue envelope")],
            forSound: played.id, deviceID: device
        )
        let allowed = try await search.search(arguments)
        #expect(allowed["results"]?.array?.first?["time"]?.string == AgentTools.format(earlier))
        let link = try #require(result["passage"]?["link"])
        let passage = try answer(await search.call("moment", arguments: ["link": link]))
        #expect(passage["time"]?.string == AgentTools.format(earlier))
    }

    @Test(.timeLimit(.minutes(1))) func aHiddenStillPictureDoesNotHideSpeechOverAnotherDisplay() async throws {
        let (library, location) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        func date(_ offset: TimeInterval) -> Date { start.addingTimeInterval(offset) }
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 2, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        // Display 1 still holds the private picture when the user switches back to it.
        for (id, display, app, time) in [(1, 1, "private", 0.0), (2, 2, "editor", 10.0), (3, 1, "editor", 20.0)] {
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: app, appName: app, windowTitle: nil, url: nil, displayID: UInt32(display),
                startDate: date(time), endDate: date(time + 10)
            ))
            if id < 3 {
                try await library.insert(FrameRecord(
                    id: Int64(id), date: date(time), chunkID: Int64(display), chunkIndex: 0, windowSpanID: Int64(id)
                ))
            }
        }
        let sound = try await library.beginSound(.system, at: start)
        try await library.endSound(id: sound.id, at: date(30), byteCount: 1)
        let speech = [12.0, 22.0].map { HeardSpeech(startDate: date($0), endDate: date($0 + 2), text: "Lighthouse") }
        try await library.storeTestSpeech(speech, forSound: sound.id, deviceID: device)
        let search = tools(library, location, excluding: ["private"])
        let result = try #require(try await search.search(["query": "lighthouse"])["results"]?.array?.first)
        #expect(result["time"]?.string == AgentTools.format(date(12)))
        #expect(result["bundleID"]?.string == "editor")
    }

    /// Each picture has different text, but the passage that matches appears in every one.
    @Test(.timeLimit(.minutes(1))) func anUnfinishedMovieCannotUseUpTheSearchLimit() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentAccessTests-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let agent = tools(library, location)
        let hidden = tools(library, location, excluding: ["editor"])
        func date(_ id: Int64) -> Date { start.addingTimeInterval(Double(id)) }
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Coast", url: nil, displayID: 1, startDate: start, endDate: date(42)
        ))
        var readings: Set<Int64> = []
        func addMovie(_ chunk: Int64, ids: ClosedRange<Int64>) async throws -> ChunkWriter {
            let path = "\(chunk).mov"
            let writer = try await ChunkWriter(url: location.chunkURL(relativePath: path), width: 640, height: 360)
            try await library.insert(ChunkRecord(id: chunk, relativePath: path, displayID: 1, width: 640, height: 360, startDate: date(ids.lowerBound)))
            for id in ids {
                let lines = ["harbor", "page \(id)"]
                let index = try await writer.append(TestImages.pixelBuffer(lines: lines, width: 640, height: 360))
                try await library.insert(FrameRecord(id: id, date: date(id), chunkID: chunk, chunkIndex: index, windowSpanID: 1))
                let reading = TextReading(source: .recognition, passages: lines.map { .init(part: .frontWindow, text: $0) })
                readings.insert(try #require(try await library.setReading(reading, forFrame: id)))
            }
            return writer
        }
        func results(_ tools: AgentTools, _ options: [String: JSONValue] = [:]) async throws -> [JSONValue] {
            var arguments = options
            arguments["query"] = "harbor"
            let result = try answer(await tools.call("search", arguments: arguments))
            return try #require(result["results"]?.array)
        }

        let first = try await addMovie(1, ids: 1...1)
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: first.finish())
        let next = try await addMovie(2, ids: 2...41)
        #expect(readings.count == 41)
        // Two newer readings fill the small request. Forty fill the default request.
        let firstThree: [String: JSONValue] = ["limit": 1, "to": .string(AgentTools.format(date(3)))]
        for options in [firstThree, [:]] {
            let matches = try await results(agent, options)
            #expect(matches.first?["time"]?.string == AgentTools.format(date(1)))
            #expect(matches.first?["passage"]?["text"]?.string == "harbor")
        }
        #expect(try await results(agent, ["from": .string(AgentTools.format(date(2)))]).isEmpty)
        #expect(try await results(hidden).isEmpty)

        try await library.sealChunk(id: 2, frameCount: 40, byteCount: next.finish())
        #expect(try await results(agent, firstThree).first?["time"]?.string == AgentTools.format(date(3)))
        #expect(try await results(agent, ["limit": 1]).first?["time"]?.string == AgentTools.format(date(41)))
        #expect(try await results(agent, ["to": .string(AgentTools.format(date(40)))]).first?["time"]?.string == AgentTools.format(date(40)))
        #expect(try await results(hidden).isEmpty)
        try await addExcludedWindow(in: library, from: date(2), to: date(42))
        let filtered = tools(library, location, excluding: ["private"])
        #expect(try await results(filtered, ["limit": 1]).first?["time"]?.string == AgentTools.format(date(1)))
        #expect(try await results(agent, ["limit": 1]).first?["time"]?.string == AgentTools.format(date(41)))
    }

    @Test(.timeLimit(.minutes(1))) func aPeriodKeepsSearchResultsWithinIt() async throws {
        let (library, _) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, app: "a", title: "One", text: "budget for the spring")
        try await record(2, in: library, minutes: 60, app: "b", title: "Two", text: "budget review notes")
        try await record(3, in: library, minutes: 120, app: "c", title: "Three", text: "unrelated")

        let all = try await library.search(SearchQuery(text: "budget"))
        #expect(Set(all.map(\.frame?.id)) == [1, 2])
        let early = DateInterval(start: start.addingTimeInterval(-60), end: start.addingTimeInterval(30 * 60))
        let found = try await library.search(SearchQuery(text: "budget", period: early))
        #expect(found.map(\.frame?.id) == [1])
        // The passage that led to a result is named.
        let passageID = try #require(found.first?.passageID)
        #expect(try await library.passages(identifiers: [passageID]).first?.text == "budget for the spring")
        // A period alone gives the windows in front within it.
        let late = DateInterval(start: start.addingTimeInterval(50 * 60), end: start.addingTimeInterval(130 * 60))
        #expect(try await library.search(SearchQuery(period: late)).map(\.frame?.id) == [3, 2])
    }

    @Test(.timeLimit(.minutes(1))) func appsAndAPeriodAreSearchedWhateverTheRestOfTheLibraryHolds() async throws {
        let (library, _) = try await makeLibrary()
        // More passages with the word, all of one score, than a search ranks; the oldest are
        // the ones asked for, and the newest outrank them.
        for id in Int64(1)...150 {
            try await record(id, in: library, minutes: Double(id) * 10, app: id <= 5 ? "a" : "editor", text: String(format: "harbor note %03d", id))
        }
        #expect(try await library.search(SearchQuery(text: "harbor")).count == 100)
        let early = DateInterval(start: start, end: start.addingTimeInterval(105 * 60))
        #expect(try await library.search(SearchQuery(text: "harbor", period: early)).map(\.frame?.id) == Array((1...10).reversed()))
        #expect(try await library.search(SearchQuery(text: "harbor", bundleIDs: ["a"])).map(\.frame?.id) == Array((1...5).reversed()))
        #expect(try await library.search(SearchQuery(text: "harbor", bundleIDs: ["a"], period: early)).map(\.frame?.id) == Array((1...5).reversed()))
        // A period that holds most of the library is read by passing over whole tables, not by
        // looking up each row, and finds the same.
        let most = DateInterval(start: start, end: start.addingTimeInterval(1495 * 60))
        #expect(try await library.search(SearchQuery(text: "harbor", period: most)).map(\.frame?.id) == Array((50...149).reversed()))
        // With neither apps nor a period, or with a period that holds everything, nothing is worked out.
        #expect(try await library.scope(of: SearchQuery(text: "harbor"), periods: nil, withPictures: true) == nil)
        let all = DateInterval(start: start.addingTimeInterval(-60), end: start.addingTimeInterval(2000 * 60))
        #expect(try await library.scope(of: SearchQuery(text: "harbor"), periods: [all], withPictures: true) == nil)
        let scope = try #require(try await library.scope(of: SearchQuery(text: "harbor", bundleIDs: ["a"]), periods: nil, withPictures: false))
        #expect(scope.pictures == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aResultIsTheLastMomentInsideTheAppsAndThePeriod() async throws {
        let (library, _) = try await makeLibrary()
        // The same text in windows that the system describes in no way, so the same reading, in two apps and at three times.
        try await record(1, in: library, minutes: 0, app: "a", text: "lighthouse keeper")
        try await record(2, in: library, minutes: 60, app: "b", text: "lighthouse keeper")
        try await record(3, in: library, minutes: 120, app: "a", text: "lighthouse keeper")
        #expect(try await library.search(SearchQuery(text: "lighthouse")).map(\.frame?.id) == [3])
        #expect(try await library.search(SearchQuery(text: "lighthouse", bundleIDs: ["b"])).map(\.frame?.id) == [2])
        let first = DateInterval(start: start, end: start.addingTimeInterval(90 * 60))
        #expect(try await library.search(SearchQuery(text: "lighthouse", bundleIDs: ["a"], period: first)).map(\.frame?.id) == [1])
        #expect(try await library.search(SearchQuery(text: "lighthouse", period: first)).map(\.frame?.id) == [2])
        #expect(try await library.search(SearchQuery(text: "lighthouse", bundleIDs: ["c"])).isEmpty)
    }

    /// The same passage in two readings that look nothing alike makes two results.
    @Test(.timeLimit(.minutes(1))) func oneFoundPassageCanLeadToSeveralResults() async throws {
        let (library, location) = try await makeLibrary()
        for (id, app, other) in [(Int64(1), "one", "first page"), (2, "two", "second page")] {
            try await record(id, in: library, minutes: Double(id) * 60, app: app, title: app, text: "harbor")
            try await library.setReading(TextReading(source: .recognition, passages: [
                .init(part: .frontWindow, text: "harbor"), .init(part: .frontWindow, text: other),
            ]), forFrame: id)
        }
        let found = try #require(try await tools(library, location).search(["query": "harbor"])["results"]?.array)
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0["passage"]?["text"] == "harbor" })
    }

    @Test(.timeLimit(.minutes(1))) func agentsSearchWithinSites() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, app: "browser", url: "https://www.example.org/a", text: "budget for the spring")
        try await record(2, in: library, minutes: 10, app: "browser", url: "https://news.example.net/b", text: "budget review")
        let tools = tools(library, location)
        // By host, by the site's name without "www." or by a page's address.
        for site in ["www.example.org", "example.org", "https://www.example.org/elsewhere"] {
            let found = try answer(await tools.call("search", arguments: ["query": "budget", "sites": [.string(site)]]))
            #expect(found["results"]?.array?.compactMap { $0["url"]?.string } == ["https://www.example.org/a"])
        }
        // A site that was not recorded has no results, as one that only an excluded app showed has none.
        let unknown = try answer(await tools.call("search", arguments: ["query": "budget", "sites": ["nowhere.test"]]))
        #expect(unknown == ["results": []])
    }

    @Test(.timeLimit(.minutes(1))) func agentsSearchAboutAPersonByHandle() async throws {
        let (library, location) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "OTHER", model: "Test1,1")
        let message = InteractionValue(
            type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received", groupIdentifier: "any;-;ana@example.com", isGroup: false,
            entities: [
                InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "ana@example.com", name: "Ana", handleType: "email"),
                InteractionValue.Entity(role: "recipientHandles", type: "PersonHandle", identifier: "me@example.com", name: "Me", handleType: "email"),
            ]
        )
        // A note that names her, later.
        try await record(1, in: library, minutes: 5, text: "call Ana about the lease")
        try await library.insert(EventRecord(
            kind: SpanRecord.interactionKind, deviceID: device, date: start, identifier: "a", value: StateReading.encoded(message), source: "test"
        ))
        let tools = tools(library, location)
        let found = try answer(await tools.call("search", arguments: ["people": ["ANA@example.com"]]))
        let results = try #require(found["results"]?.array)
        #expect(results.count == 2)
        #expect(results.first?["interaction"]?["title"]?.string == "Message from Ana")
        // The user's own handle is not among the people, here or in the list of people.
        #expect(results.first?["interaction"]?["people"]?.array?.compactMap { $0["handle"]?.string } == ["ana@example.com"])
        #expect(results.first?["interaction"]?["conversation"]?.string == "any;-;ana@example.com")
        // Nothing was recorded at its moment on this Mac.
        #expect(results.first?["moment"] == nil)
        // What her name alone led to says so.
        #expect(results.last?["nameMatch"] == ["name": "Ana", "in": "text", "nameIsShared": false])
        #expect(results.last?["interaction"] == nil)
        let people = try answer(await tools.call("people", arguments: [:]))
        #expect(people["people"]?.array?.flatMap { $0["handles"]?.array ?? [] }.compactMap { $0["handle"]?.string } == ["ana@example.com"])
        // A person is found by a part of the name or of the handle, and by when they were last in touch.
        for (key, value, isListed) in [
            ("name", "an", true), ("name", "ANA@example", true), ("name", "Ben", false),
            ("before", AgentTools.format(start), true), ("before", AgentTools.format(start.addingTimeInterval(-1)), false),
        ] {
            let listed = try answer(await tools.call("people", arguments: [key: .string(value)]))["people"]?.array
            #expect(listed?.isEmpty == !isListed, "\(key) \(value)")
        }
        let unknown = await tools.call("search", arguments: ["people": ["nobody@example.com"]])
        #expect(unknown["isError"] == true)
    }

    // MARK: Marked moments

    private func hold(_ text: String, in library: Library, app: String, from first: Date, to last: Date?) async throws {
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: first, endDate: last, resolution: 0,
            identifier: nil, value: StateReading.encoded(WindowContentValue(bundleID: app, elementCount: 1)), source: "test"
        ), text: TextReading(windowLines: [text]))
    }

    /// Compare the library with the agent to catch matches lost only in the final presentation.
    private func checkMarker(
        _ words: String, in library: Library, agent: AgentTools, excluding apps: Set<String>, at marker: Date?
    ) async throws {
        agent.exclusions.set(apps)
        let query = SearchQuery(text: words, isLimitedToMarked: true)
        let direct = try await library.search(query, hiding: apps)
        let reply = try await agent.search(["query": .string(words), "markers": true])
        let items = try #require(reply["results"]?.array)
        let dates = marker.map { [$0] } ?? []
        #expect(direct.map(\.date) == dates, "Marked query \(words)")
        #expect(items.count == dates.count, "Marked query \(words)")
        if let marker {
            #expect(items.first?["time"]?.string == AgentTools.format(marker))
            #expect(items.first?["moment"]?.string == LibraryLink.moment(of: marker).url(scheme: "test-links").absoluteString)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["reader", "ReAdEr", ""])
    func aMarkerChecksTheAppThatHeldTheWords(_ app: String) async throws {
        let (library, location) = try await makeLibrary()
        try await library.insert(FrameRecord(id: 1, date: start + 1, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await hold("Hawfinch", in: library, app: app, from: start + 2, to: start + 4)
        let marker = start + 2.5
        try await library.addMarker(at: marker)
        let agent = tools(library, location)
        for excluded: Set<String> in [[], ["MacCatalyst.READER"], []] {
            // Words that name no app are of no excluded app.
            let visible = excluded.isEmpty || app.isEmpty
            try await checkMarker("hawfinch", in: library, agent: agent, excluding: excluded, at: visible ? marker : nil)
            let plain = try await agent.search(["query": "hawfinch"])
            #expect(plain["results"]?.array?.count == (visible ? 1 : 0))
            try await checkMarker("", in: library, agent: agent, excluding: excluded, at: marker)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aHiddenReadingSuppliesNoneOfTheWords() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, title: "Harbor", url: "https://example.com", text: "Atlas Cardinal")
        try await hold("Linnet", in: library, app: "other", from: start + 1, to: nil)
        try await hold("Hawfinch Cardinal", in: library, app: "reader", from: start + 2, to: nil)
        let marker = start + 2.5
        try await library.addMarker(at: marker)
        let agent = tools(library, location)
        let hidden: Set<String> = ["reader"]
        for words in ["hawfinch", "atlas hawf", "harbor hawf", "hawfinch atl"] {
            try await checkMarker(words, in: library, agent: agent, excluding: ["reader.two"], at: marker)
            try await checkMarker(words, in: library, agent: agent, excluding: hidden, at: nil)
        }
        // Without the reader, the text of the other app is the latest there is.
        try await checkMarker("linnet", in: library, agent: agent, excluding: hidden, at: marker)
        for words in ["", "atlas", "harbor", "atlas har", "cardinal"] {
            try await checkMarker(words, in: library, agent: agent, excluding: hidden, at: marker)
        }
        let marked = SearchQuery(text: "hawfinch", bundleIDs: ["editor"], hosts: ["example.com"], isLimitedToMarked: true)
        #expect(try await library.search(marked).map(\.date) == [marker])
        #expect(try await library.search(marked, hiding: hidden).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aMarkerChecksThePictureAndTheObservationAtTheirOwnTimes() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, title: "Harbor", text: "Atlas")
        try await hold("Hawfinch", in: library, app: "reader", from: start + 2, to: start + 4)
        let marker = start + 2.5
        try await library.addMarker(at: marker)
        let agent = tools(library, location)
        let hidden: Set<String> = ["private"]
        try await addExcludedWindow(in: library, from: start + 2, to: start + 2.25)
        try await checkMarker("hawfinch", in: library, agent: agent, excluding: hidden, at: marker)
        try await checkMarker("atlas", in: library, agent: agent, excluding: hidden, at: marker)
        try await checkMarker("harbor", in: library, agent: agent, excluding: hidden, at: marker)
        try await addExcludedWindow(in: library, from: start, to: start + 0.5)
        try await checkMarker("atlas", in: library, agent: agent, excluding: hidden, at: nil)
        try await checkMarker("", in: library, agent: agent, excluding: hidden, at: nil)
        try await checkMarker("atlas hawf", in: library, agent: agent, excluding: [], at: marker)
    }

    @Test(.timeLimit(.minutes(1))) func markerTextStartsWithItsObservationAndStopsAtItsEnd() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, text: "Atlas")
        try await hold("Hawfinch", in: library, app: "reader", from: start + 2, to: start + 4)
        let agent = tools(library, location)
        for offset in [1, 2, 4] {
            let marker = start + Double(offset)
            try await library.addMarker(at: marker)
            try await checkMarker("hawfinch", in: library, agent: agent, excluding: ["other"], at: offset == 2 ? marker : nil)
            _ = try await library.toggleMarker(at: marker, within: marker...marker)
        }
    }

    private func checkMarkedLimit(_ query: SearchQuery, hiding apps: Set<String> = [], in library: Library, agent: AgentTools, dates: [Date]) async throws {
        let direct = try await library.search(query, limit: 2, hiding: apps)
        #expect(direct.map(\.date) == dates)

        agent.exclusions.set(apps)
        var arguments: [String: JSONValue] = ["query": .string(query.text), "markers": true, "limit": .integer(2)]
        if !query.bundleIDs.isEmpty { arguments["apps"] = .array(query.bundleIDs.map(JSONValue.string)) }
        if !query.hosts.isEmpty { arguments["sites"] = .array(query.hosts.map(JSONValue.string)) }
        if let period = query.period {
            arguments["from"] = .string(AgentTools.format(period.start))
            arguments["to"] = .string(AgentTools.format(period.end))
        }
        let reply = try answer(await agent.call("search", arguments: arguments))
        let items = try #require(reply["results"]?.array)
        #expect(items.count == dates.count)
        #expect(items.compactMap { $0["time"]?.string } == dates.map(AgentTools.format))
        #expect(items.compactMap { $0["moment"]?.string } == dates.map { LibraryLink.moment(of: $0).url(scheme: "test-links").absoluteString })
    }

    @Test(.timeLimit(.minutes(1))) func repeatedMarkersCountOnceTowardTheLimit() async throws {
        let (library, location) = try await makeLibrary()
        let agent = tools(library, location)
        try await record(1, in: library, minutes: 0, text: "Atlas")
        try await record(2, in: library, minutes: 1, text: "Atlas")
        try await library.addMarker(at: start + 1)
        for newest in [start + 62, start + 64] {
            try await library.addMarker(at: newest - 1)
            try await library.addMarker(at: newest)
            for words in ["", "atlas"] {
                var query = SearchQuery(text: words, isLimitedToMarked: true)
                try await checkMarkedLimit(query, in: library, agent: agent, dates: [newest, start + 1])
                #expect(try await library.search(query, limit: 0).isEmpty)
                query.period = DateInterval(start: start + 60, end: newest)
                try await checkMarkedLimit(query, in: library, agent: agent, dates: [newest])
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aFrameCountsAtItsNewestEligibleMarker() async throws {
        let (library, location) = try await makeLibrary()
        let agent = tools(library, location)
        try await record(1, in: library, minutes: 0, title: "Harbor", url: "https://example.com", text: "Atlas Hawfinch")
        try await record(2, in: library, minutes: 1, app: "reader", title: "Harbor", url: "https://example.org", text: "Atlas Hawfinch")
        try await record(3, in: library, minutes: 2, title: "Harbor", url: "https://example.com", text: "Atlas")
        try await hold("Hawfinch", in: library, app: "editor", from: start + 121, to: start + 125)
        try await hold("Hawfinch", in: library, app: "reader", from: start + 125, to: nil)
        for offset in [1, 61, 121, 122, 123, 124, 125] { try await library.addMarker(at: start + Double(offset)) }
        var query = SearchQuery(text: "hawfinch", isLimitedToMarked: true)
        try await checkMarkedLimit(query, in: library, agent: agent, dates: [start + 125, start + 61])
        query.bundleIDs = ["editor"]
        query.hosts = ["example.com"]
        try await checkMarkedLimit(query, in: library, agent: agent, dates: [start + 125, start + 1])
        query.bundleIDs = []
        query.hosts = []
        // At the marker of the reader's window, the picture before it is the latest there is.
        for words in ["hawfinch", "atlas hawf", "harbor hawf"] {
            query.text = words
            try await checkMarkedLimit(query, hiding: ["reader"], in: library, agent: agent, dates: [start + 124, start + 61])
        }
        query.period = DateInterval(start: start + 61, end: start + 125)
        try await checkMarkedLimit(query, hiding: ["reader"], in: library, agent: agent, dates: [start + 124, start + 61])
        query.period = nil
        query.text = ""
        try await checkMarkedLimit(query, hiding: ["reader"], in: library, agent: agent, dates: [start + 125, start + 61])
    }

    @Test(.timeLimit(.minutes(1))) func aMarkerUsesTheLatestActiveTextAcrossTiesAndOtherActivity() async throws {
        let (library, _) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, title: "Harbor", url: "https://example.com", text: "Atlas")
        try await hold("Linnet", in: library, app: "editor", from: start + 1, to: nil)
        try await hold("Cardinal", in: library, app: "editor", from: start + 2, to: start + 67)
        try await hold("Hawfinch", in: library, app: "reader", from: start + 2, to: start + 66)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: "noInput", deviceID: device, startDate: start + 3, endDate: nil,
            resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        let later = start.addingTimeInterval(90 * 86_400)
        for marker in [start + 1, start + 2, start + 3, start + 62, start + 63, start + 66, start + 67, later] {
            try await library.addMarker(at: marker)
        }
        var query = SearchQuery(
            text: "atlas hawfinch", bundleIDs: ["editor"], hosts: ["example.com"], isLimitedToMarked: true,
            period: DateInterval(start: start + 2, end: start + 66)
        )
        // Several markers show this one frame. The newest matching marker wins.
        #expect(try await library.search(query).map(\.date) == [start + 63])
        let hidden: Set<String> = ["reader"]
        for date in [start + 2, start + 3, start + 62, start + 63] {
            var point = query
            point.period = DateInterval(start: date, duration: 0)
            #expect(try await library.search(point).map(\.date) == [date])
            #expect(try await library.search(point, hiding: hidden).isEmpty)
            // The editor's text, which the reader's was in front of for the user.
            point.text = "cardinal"
            #expect(try await library.search(point, hiding: hidden).map(\.date) == [date])
        }
        #expect(try await library.search(query, hiding: hidden).isEmpty)
        query.text = "harbor cardinal"
        #expect(try await library.search(query, hiding: hidden).map(\.date) == [start + 66])
        query.text = "linnet"
        #expect(try await library.search(query, hiding: hidden).isEmpty)
        query.period = nil
        #expect(try await library.search(query, hiding: hidden).map(\.date) == [later])
        for date in [start + 1, start + 67, later] {
            query.period = DateInterval(start: date, duration: 0)
            #expect(try await library.search(query, hiding: hidden).map(\.date) == [date])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aMarkerPreservesThePictureWhenTheActiveSpanHasNoReading() async throws {
        let (library, _) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, text: "Atlas")
        try await hold("Linnet", in: library, app: "editor", from: start + 1, to: start + 5)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: start + 2, endDate: start + 4, resolution: 0,
            identifier: nil, value: StateReading.encoded(WindowContentValue(bundleID: "editor", elementCount: 0)), source: "test"
        ))
        let later = start.addingTimeInterval(90 * 86_400)
        for marker in [start + 2, start + 4, later] { try await library.addMarker(at: marker) }
        var query = SearchQuery(text: "linnet", isLimitedToMarked: true)
        #expect(try await library.search(query).map(\.date) == [start + 4])
        query.period = DateInterval(start: start + 2, duration: 0)
        #expect(try await library.search(query).isEmpty)
        query.period = nil
        query.text = "atlas"
        #expect(try await library.search(query).map(\.date) == [later])
        for date in [start + 2, start + 4, later] {
            query.period = DateInterval(start: date, duration: 0)
            #expect(try await library.search(query).map(\.date) == [date])
        }
    }

    // MARK: Protocol

    private func request(_ method: String, id: Int = 1, params: [String: JSONValue] = [:], version: String? = "2026-07-28") -> AgentMessage {
        var params = params
        if let version {
            params["_meta"] = [
                "io.modelcontextprotocol/protocolVersion": .string(version),
                "io.modelcontextprotocol/clientCapabilities": [:],
            ]
        }
        return AgentMessage(id: .integer(Int64(id)), method: method, params: .object(params))
    }

    private func reply(_ handler: AgentProtocol, _ message: AgentMessage, in session: AgentSession = AgentSession()) async throws -> JSONValue {
        let answer = try #require(await handler.reply(to: message, in: session, revision: handler.tools.revision))
        var holds = true
        if case .tool(_, let revision, _, _) = answer { holds = handler.tools.holds(revision) }
        let data = handler.encoded(answer, holds: holds)
        #expect(!data.contains(UInt8(ascii: "\n")))
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    @Test(.timeLimit(.minutes(1))) func requestsOfTheStatelessVersionAreAnsweredEachOnItsOwn() async throws {
        let (library, location) = try await makeLibrary()
        let handler = AgentProtocol(tools: tools(library, location))

        let discovery = try await reply(handler, request("server/discover"))
        #expect(discovery["result"]?["supportedVersions"] == ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
        #expect(discovery["result"]?["resultType"] == "complete")
        #expect(discovery["result"]?["capabilities"]?["tools"] != nil)
        #expect(discovery["result"]?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"]?.string != nil)

        let list = try await reply(handler, request("tools/list", id: 2))
        #expect(list["id"] == 2)
        #expect(list["result"]?["tools"]?.array?.compactMap { $0["name"]?.string } == ["search", "timeline", "moment", "moment_image", "apps", "people", "devices"])
        for tool in list["result"]?["tools"]?.array ?? [] { #expect(tool["annotations"]?["readOnlyHint"] == true) }

        let unsupported = try await reply(handler, request("tools/list", params: [:], version: "1900-01-01"))
        #expect(unsupported["error"]?["code"] == -32022)
        #expect(unsupported["error"]?["data"]?["supported"] == ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
        #expect(unsupported["error"]?["data"]?["requested"] == "1900-01-01")

        let noCapabilities = AgentMessage(id: 3, method: "tools/list", params: ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]])
        #expect(try await reply(handler, noCapabilities)["error"]?["code"] == -32602)
        #expect(try await reply(handler, request("resources/list"))["error"]?["code"] == -32601)
        #expect(try await reply(handler, request("tools/call", params: ["name": "erase"]))["error"]?["code"] == -32602)
        // A notification is not answered.
        #expect(await handler.reply(to: AgentMessage(id: nil, method: "notifications/initialized"), in: AgentSession(), revision: handler.tools.revision) == nil)
        // A version of the handshake's era named in _meta needs the handshake.
        #expect(try await reply(handler, request("tools/list", version: "2025-11-25"))["error"]?["code"] == -32602)
    }

    /// The results that 2026-07-28 makes cacheable say how long a client may keep them and
    /// whether a cache may share them: the discovery's instructions name this Mac's time zone
    /// and first recording, the tools are the same for every user.
    @Test(.timeLimit(.minutes(1))) func cacheableResultsSayHowLongToKeepThem() async throws {
        let (library, location) = try await makeLibrary()
        let handler = AgentProtocol(tools: tools(library, location))

        let discovery = try await reply(handler, request("server/discover"))
        #expect(discovery["result"]?["ttlMs"] == 0)
        #expect(discovery["result"]?["cacheScope"] == "private")
        let list = try await reply(handler, request("tools/list"))
        #expect(list["result"]?["ttlMs"] == 3_600_000)
        #expect(list["result"]?["cacheScope"] == "public")
        let call = try await reply(handler, request("tools/call", params: ["name": "apps"]))
        #expect(call["result"]?["ttlMs"] == nil)
        #expect(call["result"]?["cacheScope"] == nil)

        // The versions with a handshake have no cache hints.
        let session = AgentSession()
        _ = try await reply(handler, request("initialize", params: ["protocolVersion": "2025-11-25"], version: nil), in: session)
        let earlierList = try await reply(handler, request("tools/list", version: nil), in: session)
        #expect(earlierList["result"]?["ttlMs"] == nil)
        #expect(earlierList["result"]?["cacheScope"] == nil)
    }

    /// 2026-07-28 has no `ping`; the versions with a handshake do.
    @Test(.timeLimit(.minutes(1))) func pingIsAnsweredOnlyAfterAHandshake() async throws {
        let (library, location) = try await makeLibrary()
        let handler = AgentProtocol(tools: tools(library, location))
        #expect(try await reply(handler, request("ping"))["error"]?["code"] == -32601)

        let session = AgentSession()
        _ = try await reply(handler, request("initialize", params: ["protocolVersion": "2025-06-18"], version: nil), in: session)
        #expect(try await reply(handler, request("ping", version: nil), in: session)["result"] == [:])
    }

    /// What a line holds for a connection, as JSON: each answer ready without work, and for
    /// each message, its method.
    private func parse(_ line: String, _ handler: AgentProtocol, settledOn version: String? = nil) throws -> (answers: [JSONValue], methods: [String], isBatch: Bool) {
        let session = AgentSession()
        session.handshakeVersion.withLock { $0 = version }
        let received = handler.read(Data(line.utf8), in: session)
        var answers: [JSONValue] = []
        var methods: [String] = []
        for element in received.elements {
            switch element {
            case .answer(let data): answers.append(try JSONDecoder().decode(JSONValue.self, from: data))
            case .message(let message): methods.append(message.method)
            }
        }
        return (answers, methods, received.isBatch)
    }

    /// Text that is not JSON is a parse error; JSON that is not a message is an invalid
    /// request, answered with the request's id when it can be read; an agent's answer is
    /// not answered.
    @Test(.timeLimit(.minutes(1))) func linesAreReadAsJSONRPCMessages() async throws {
        let (library, location) = try await makeLibrary()
        let handler = AgentProtocol(tools: tools(library, location))

        // A parse error has no id to give: 2025-11-25 and later leave it out, earlier
        // versions write JSON-RPC's null.
        let unparsed = try parse("not json", handler)
        #expect(unparsed.answers.first?["error"]?["code"] == -32700)
        #expect(unparsed.answers.first?.object?.keys.contains("id") == false)
        #expect(try parse("not json", handler, settledOn: "2025-11-25").answers.first?.object?.keys.contains("id") == false)
        let earlier = try parse("{\"jsonrpc\":", handler, settledOn: "2025-06-18").answers.first
        #expect(earlier?["error"]?["code"] == -32700)
        #expect(earlier?["id"] == .null)

        let invalid: [(line: String, id: JSONValue?)] = [
            ("42", nil),
            (#""tools/list""#, nil),
            (#"{"id":1,"method":"tools/list"}"#, nil),
            (#"{"jsonrpc":"1.0","id":1,"method":"tools/list"}"#, nil),
            (#"{"jsonrpc":"2.0","id":null,"method":"tools/list"}"#, nil),
            (#"{"jsonrpc":"2.0","id":true,"method":"tools/list"}"#, nil),
            (#"{"jsonrpc":"2.0","id":{"a":1},"method":"tools/list"}"#, nil),
            (#"{"jsonrpc":"2.0","id":7,"method":5}"#, 7),
            (#"{"jsonrpc":"2.0","id":"a","method":null}"#, "a"),
            (#"{"jsonrpc":"2.0","id":8}"#, 8),
            (#"{"jsonrpc":"2.0","id":9,"method":"tools/list","params":"all"}"#, 9),
            (#"{"jsonrpc":"2.0","id":10,"method":"tools/list","params":[1]}"#, 10),
        ]
        for (line, id) in invalid {
            let read = try parse(line, handler)
            #expect(read.methods.isEmpty, "\(line)")
            #expect(read.answers.count == 1, "\(line)")
            #expect(read.answers.first?["error"]?["code"] == -32600, "\(line)")
            #expect(read.answers.first?["id"] == id, "\(line)")
        }
        // A request with id null is not answered with id null either, on a connection whose
        // version leaves an unknown id out.
        #expect(try parse(#"{"jsonrpc":"2.0","id":null,"method":"tools/list"}"#, handler).answers.first?.object?.keys.contains("id") == false)

        // Answers from the agent go to no request of this server and are not answered.
        for line in [#"{"jsonrpc":"2.0","id":1,"result":{}}"#, #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"x"}}"#] {
            let read = try parse(line, handler)
            #expect(read.answers.isEmpty && read.methods.isEmpty, "\(line)")
        }

        let request = try parse(#"{"jsonrpc":"2.0","id":"x","method":"tools/list","params":{}}"#, handler)
        #expect(request.methods == ["tools/list"])
        #expect(try parse(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, handler).methods == ["notifications/initialized"])
    }

    /// 2025-03-26 has batches; the versions after it took them out, and an array is an
    /// invalid request for them.
    @Test(.timeLimit(.minutes(1))) func onlyTheVersionWithBatchesReadsAnArrayAsOne() async throws {
        let (library, location) = try await makeLibrary()
        let handler = AgentProtocol(tools: tools(library, location))
        let batch = #"[{"jsonrpc":"2.0","id":1,"method":"tools/list"},{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":2,"method":4}]"#

        for version in [nil, "2025-11-25", "2025-06-18"] {
            let read = try parse(batch, handler, settledOn: version)
            #expect(!read.isBatch)
            #expect(read.methods.isEmpty)
            #expect(read.answers.count == 1)
            #expect(read.answers.first?["error"]?["code"] == -32600)
        }
        let read = try parse(batch, handler, settledOn: "2025-03-26")
        #expect(read.isBatch)
        #expect(read.methods == ["tools/list", "notifications/initialized"])
        #expect(read.answers.first?["error"]?["code"] == -32600)
        #expect(read.answers.first?["id"] == 2)
        // The handshake settles the version as its line is read, before it is answered, so
        // the line after it is read under that version.
        let session = AgentSession()
        _ = handler.read(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#.utf8), in: session)
        #expect(handler.read(Data(batch.utf8), in: session).isBatch)
        // An empty batch is one invalid request, not a batch.
        let empty = try parse("[]", handler, settledOn: "2025-03-26")
        #expect(!empty.isBatch)
        #expect(empty.answers.first?["error"]?["code"] == -32600)
        #expect(empty.answers.first?["id"] == .null)
    }

    @Test(.timeLimit(.minutes(1))) func clientsOfEarlierVersionsOpenWithAHandshake() async throws {
        let (library, location) = try await makeLibrary()
        let handler = AgentProtocol(tools: tools(library, location))
        let session = AgentSession()

        // Without the handshake or a version, a request is refused with what to do.
        #expect(try await reply(handler, request("tools/list", version: nil), in: session)["error"]?["code"] == -32602)

        let opening = try await reply(handler, request("initialize", params: ["protocolVersion": "2025-06-18"], version: nil), in: session)
        #expect(opening["result"]?["protocolVersion"] == "2025-06-18")
        #expect(opening["result"]?["capabilities"]?["tools"] != nil)
        #expect(opening["result"]?["instructions"]?.string?.contains("test-links://") == true)
        #expect(opening["result"]?["resultType"] == nil)

        let list = try await reply(handler, request("tools/list", id: 2, version: nil), in: session)
        #expect(list["result"]?["tools"]?.array?.count == 7)
        #expect(list["result"]?["resultType"] == nil)

        // The form of an answer, and the answer as a value, came with 2025-06-18.
        for (version, isKnown) in [("2025-11-25", true), ("2025-06-18", true), ("2025-03-26", false), ("2024-11-05", false)] {
            let session = AgentSession()
            _ = try await reply(handler, request("initialize", params: ["protocolVersion": .string(version)], version: nil), in: session)
            let tools = try #require(try await reply(handler, request("tools/list", version: nil), in: session)["result"]?["tools"]?.array)
            #expect(tools.filter { $0["outputSchema"] != nil }.count == (isKnown ? 6 : 0))
            let call = try await reply(handler, request("tools/call", params: ["name": "apps"], version: nil), in: session)
            #expect((call["result"]?["structuredContent"] != nil) == isKnown)
            #expect(call["result"]?["content"]?.array?.first?["text"]?.string?.isEmpty == false)
        }

        // A version this server does not know is answered with the newest it does.
        let other = try await reply(handler, request("initialize", params: ["protocolVersion": "2099-01-01"], version: nil))
        #expect(other["result"]?["protocolVersion"] == "2025-11-25")
    }

    // MARK: Tools

    @Test(.timeLimit(.minutes(1))) func exclusionsAloneDoNotLimitSearchToWindows() async throws {
        let (library, location) = try await makeLibrary()
        let excluded = ExcludedApps(["com.example.call"])
        let query = SearchQuery(text: "planets")
        let scope = try #require(try await Library.$hiddenApps.withValue(excluded) { try await library.scope(of: query, periods: nil, withPictures: true) })
        #expect(scope.windows.isEmpty && scope.periods == nil)
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        let reading = TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "planets")])
        try await library.setReading(reading, forFrame: 1)
        let tools = tools(library, location, excluding: excluded.identifiers)
        let found = try answer(await tools.call("search", arguments: ["query": "planets"]))
        #expect(found["results"]?.array?.count == 1)
        let device = try await library.deviceID(identifier: "TEST", model: "Test1,1")
        for (title, app) in [("Venus", "com.example.music"), ("Mercury", "com.example.call")] {
            let value = NowPlayingValue(bundleID: "com.example.helper", parentBundleID: app, title: title)
            _ = try await library.insert(SpanRecord(
                kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: start, endDate: start.addingTimeInterval(1),
                resolution: 0, identifier: "1", value: StateReading.encoded(value), source: "test"
            ))
        }
        let visible = try answer(await tools.call("search", arguments: ["query": "Venus"]))
        #expect(visible["results"]?.array?.count == 1)
        let hidden = try answer(await tools.call("search", arguments: ["query": "Mercury"]))
        #expect(hidden["results"] == [])
    }

    @Test(.timeLimit(.minutes(1))) func theSpeechOfAnExcludedAppStaysHiddenOverAnotherAppsScreen() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, text: "notes")
        let sound = try await library.beginSound(.application("com.example.call"), at: start)
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(2), byteCount: 1)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let words = HeardSpeech(startDate: start, endDate: start.addingTimeInterval(1), text: "confidential conversation")
        try await library.storeTestSpeech([words], forSound: sound.id, deviceID: device)
        try await record(4, in: library, minutes: 2, app: "com.example.call", text: "presentation")
        let allowed = tools(library, location)
        let found = try answer(await allowed.call("search", arguments: ["query": "confidential", "apps": ["com.example.call"]]))
        let result = try #require(found["results"]?.array?.first)
        #expect(result["bundleID"] == "editor")
        #expect(result["playbackBundleID"] == "com.example.call")
        #expect(result["foundBy"] == "speech")
        let link = try #require(result["passage"]?["link"])
        let excluded = tools(library, location, excluding: ["COM.example.CALL"])
        let hidden = try answer(await excluded.call("search", arguments: ["query": "confidential"]))
        #expect(hidden["results"] == [])
        #expect(await excluded.call("moment", arguments: ["link": link])["isError"] == true)
        // The picture of the other app's screen would give the time the excluded app spoke.
        let picture = await excluded.call("moment_image", arguments: ["link": link])
        #expect(picture["isError"] == true)
        #expect(picture["content"]?.array?.first?["text"]?.string?.contains("has this link") == true)
        // A copy in another app can still be seen, at that app's time.
        try await record(3, in: library, minutes: 1, text: words.text)
        let visible = try answer(await excluded.call("moment", arguments: ["link": link]))
        #expect(visible["passage"]?["text"] == .string(words.text))
    }

    @Test(.timeLimit(.minutes(1))) func speechThatNamesNoAppIsGivenWhileAnExcludedAppIsOnScreen() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, app: "com.example.vault", text: "vault")
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(2), byteCount: 1)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.storeTestSpeech([HeardSpeech(startDate: start, endDate: start.addingTimeInterval(1), text: "said aloud")], forSound: sound.id, deviceID: device)
        let moment = try answer(await tools(library, location, excluding: ["com.example.vault"]).call("moment", arguments: ["link": .string(LibraryLink.format(start))]))
        #expect(moment["screensNote"] == "No picture of the screen is held for this moment.")
        #expect(moment["speech"]?.array?.compactMap { $0["text"]?["passages"]?.array?.first?["text"]?.string } == ["said aloud"])
    }

    /// An agent can use a request's identifier again while the first request is answered.
    /// The end of the first leaves the second within reach of a cancellation and of the close.
    @Test func aFinishedRequestLeavesALaterOneWithItsIdentifierPending() async {
        func pending() -> Task<Void, Never> { Task { try? await Task.sleep(for: .seconds(3600)) } }
        var requests = AgentConnection.PendingRequests()
        let (first, second, other) = (pending(), pending(), pending())
        let (firstLifetime, secondLifetime) = (UUID(), UUID())
        requests.add(first, lifetime: firstLifetime, key: "1")
        requests.add(second, lifetime: secondLifetime, key: "1")
        requests.add(other, lifetime: UUID(), key: "2")
        #expect(requests.tasks(under: "1").count == 2)
        requests.remove(firstLifetime)
        #expect(requests.tasks(under: "1") == [second])
        for request in requests.tasks(under: "1") { request.cancel() }
        #expect(second.isCancelled && !first.isCancelled && !other.isCancelled)
        requests.remove(secondLifetime)
        #expect(requests.tasks(under: "1").isEmpty && !requests.isEmpty)
        #expect(requests.removeAll() == [other])
        #expect(requests.isEmpty)
        for request in [first, other] { request.cancel() }
    }

    /// A movie that does not hold a frame's own picture gives an agent none: the picture
    /// before it, which could show an excluded app, never stands in.
    @Test(.timeLimit(.minutes(1))) func anAgentGetsOnlyTheMomentsOwnPicture() async throws {
        let (library, location) = try await makeLibrary()
        let date = try await record(1, in: library, minutes: 1, text: "notes")
        let url = location.chunkURL(relativePath: "1.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        func write(_ count: Int) async throws {
            try? FileManager.default.removeItem(at: url)
            let writer = try await ChunkWriter(url: url, width: 640, height: 360)
            for index in 0..<count {
                _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(index)"], width: 640, height: 360))
            }
            _ = try await writer.finish()
        }
        let tools = tools(library, location)
        let arguments: [String: JSONValue] = ["link": .string(LibraryLink.format(date))]
        // The frame is the movie's second picture, and the movie holds one.
        try await write(1)
        let refused = await tools.call("moment_image", arguments: arguments)
        #expect(refused["isError"] == true)
        #expect(refused["content"]?.array?.contains { $0["type"] == "image" } != true)
        try await write(2)
        let given = await tools.call("moment_image", arguments: arguments)
        #expect(given["isError"] == false)
        #expect(given["content"]?.array?.first?["type"] == "image")
    }

    @Test(.timeLimit(.minutes(1))) func toolsAnswerWithLinksAndLeaveExcludedAppsOut() async throws {
        let (library, location) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, app: "editor", title: "Plan", text: "budget for the spring")
        try await record(2, in: library, minutes: 10, app: "secret", title: "Diary", text: "budget of my own")
        let tools = tools(library, location, excluding: ["secret"])

        let search = try answer(await tools.call("search", arguments: ["query": "budget"]))
        let results = try #require(search["results"]?.array)
        #expect(results.count == 1)
        #expect(results.first?["bundleID"] == "editor")
        let passage = try #require(results.first?["passage"]?["link"]?.string)
        #expect(passage.hasPrefix("test-links://passage/"))
        #expect(results.first?["passage"]?["text"] == "budget for the spring")

        // Following the passage's link gives its text and its moment.
        let moment = try answer(await tools.call("moment", arguments: ["link": .string(passage)]))
        #expect(moment["passage"]?["text"] == "budget for the spring")
        #expect(moment["screens"]?.array?.first?["app"] == "Editor")
        #expect(moment["screens"]?.array?.first?["text"]?["passages"]?.array?.first?["text"] == "budget for the spring")
        #expect(moment["screens"]?.array?.first?["text"]?["source"] == "picture")
        #expect(moment["windows"]?.array?.first?["link"]?.string?.hasPrefix("test-links://span/") == true)

        // The excluded app's moment shows nothing of it, and its own link leads nowhere.
        let hidden = try answer(await tools.call("moment", arguments: ["link": .string(LibraryLink.format(start.addingTimeInterval(600)))]))
        #expect(hidden["screensNote"] == "No picture of the screen is held for this moment.")
        #expect(hidden["windows"] == [])
        let app = await tools.call("moment", arguments: ["link": "test-links://app/secret"])
        #expect(app["isError"] == true)
        // An excluded app is the same app in any letter case, in every answer.
        let gone = "Nothing in the library has this link any more."
        for tool in ["moment", "moment_image"] {
            #expect(await tools.call(tool, arguments: ["link": "test-links://app/Secret"])["content"]?.array?.first?["text"]?.string == gone)
        }
        // A span of the excluded app at a time when the screen showed the editor: its
        // link leads to no moment and to no picture.
        let device = try await library.deviceID(identifier: "MAC", model: "Test1,1")
        try await library.insert(SpanRecord(
            kind: "nowPlaying", deviceID: device, startDate: start, endDate: start.addingTimeInterval(1), resolution: 0, identifier: nil,
            value: #"{"bundleID":"SECRET","title":"Song"}"#, source: "test"
        ))
        let song = try #require(try await library.spans(from: start, to: start.addingTimeInterval(1)).first { $0.kind == "nowPlaying" })
        let songLink = JSONValue.string("test-links://span/\(song.uuid.uuidString.lowercased())")
        for tool in ["moment", "moment_image"] {
            #expect(await tools.call(tool, arguments: ["link": songLink])["content"]?.array?.first?["text"]?.string == gone)
        }
        let image = await tools.call("moment_image", arguments: ["link": .string(LibraryLink.format(start.addingTimeInterval(600)))])
        #expect(image["isError"] == true)

        let timeline = try answer(await tools.call("timeline", arguments: [
            "from": .string(LibraryLink.format(start.addingTimeInterval(-60))), "to": .string(LibraryLink.format(start.addingTimeInterval(3600))),
        ]))
        #expect(timeline["items"]?.array?.compactMap { $0["bundleID"]?.string } == ["editor"])

        // What names no app, as typed text, is shown, also while an excluded app was in
        // front, in the timeline and in the moment: only what names an excluded app is
        // left out, in any letter case.
        for minutes in [0.0, 10] {
            try await library.insert(EventRecord(
                kind: InputEventRecorder.typedTextKind, deviceID: device, date: start.addingTimeInterval(minutes * 60), identifier: nil,
                value: #"{"text":"typed at \#(Int(minutes))"}"#, source: "test"
            ))
        }
        let typed = try answer(await tools.call("timeline", arguments: [
            "from": .string(LibraryLink.format(start.addingTimeInterval(-60))), "to": .string(LibraryLink.format(start.addingTimeInterval(3600))),
            "include": ["events"],
        ]))
        #expect(typed["items"]?.array?.compactMap { $0["value"]?["text"]?.string } == ["typed at 0", "typed at 10"])
        let end = start.addingTimeInterval(601)
        try await library.insert(EventRecord(
            kind: InputEventRecorder.typedTextKind, deviceID: device, date: end, identifier: nil,
            value: #"{"text":"after"}"#, source: "test"
        ))
        try await library.insert(EventRecord(
            kind: InputEventRecorder.typedTextKind, deviceID: device, date: end, identifier: nil,
            value: #"{"bundleID":"Secret","text":"of the excluded app"}"#, source: "test"
        ))
        let ending = try answer(await tools.call("timeline", arguments: [
            "from": .string(LibraryLink.format(start)), "to": .string(LibraryLink.format(end.addingTimeInterval(1))),
            "include": ["events"],
        ]))
        #expect(ending["items"]?.array?.compactMap { $0["value"]?["text"]?.string } == ["typed at 0", "typed at 10", "after"])
        let typedShown = try answer(await tools.call("moment", arguments: ["link": .string(LibraryLink.format(start.addingTimeInterval(600)))]))
        #expect(typedShown["events"]?.array?.compactMap { $0["value"]?["text"]?.string } == ["typed at 10", "after"])
        #expect(typedShown["speech"] == [])

        let apps = try answer(await tools.call("apps", arguments: [:]))
        #expect(apps["apps"]?.array?.compactMap { $0["bundleID"]?.string } == ["editor"])
        #expect(apps["apps"]?.array?.first?["link"] == "test-links://app/editor")

        // An app not recorded has no results, as an excluded one has none.
        let unknown = try answer(await tools.call("search", arguments: ["query": "budget", "apps": ["Nowhere"]]))
        #expect(unknown == ["results": []])
    }

    // MARK: Socket

    /// Writes the lines to a connection of a new server and closes the writing end; returns
    /// each line the server wrote back, until it closed the connection.
    private func exchange(_ lines: [String], library: Library, location: LibraryLocation) async throws -> [String] {
        let path = NSTemporaryDirectory() + "agents-\(UUID().uuidString.prefix(8))"
        let server = AgentServer(protocolHandler: AgentProtocol(tools: tools(library, location)), path: path)
        server.start()
        defer { server.stop() }
        let socket = try UnixSocket.connect(to: path)
        defer { close(socket) }
        #expect(UnixSocket.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: socket))
        shutdown(socket, SHUT_WR)
        let received = await Task.detached {
            var data = Data()
            var bytes = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(socket, &bytes, bytes.count)
                guard count > 0 else { break }
                data.append(contentsOf: bytes[0..<count])
            }
            return data
        }.value
        return String(decoding: received, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// Lines written to the socket are answered on it, and a connection whose agent has
    /// closed its end is still answered before it ends.
    @Test(.timeLimit(.minutes(1))) func theSocketAnswersEachLine() async throws {
        let (library, location) = try await makeLibrary()
        let path = NSTemporaryDirectory() + "agents-\(UUID().uuidString.prefix(8))"
        let server = AgentServer(protocolHandler: AgentProtocol(tools: tools(library, location)), path: path)
        server.start()
        #expect(server.isListening)
        var status = stat()
        #expect(stat(path, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o600)
        server.stop()
        #expect(stat(path, &status) != 0)

        let answers = try await exchange([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            "not json",
        ], library: library, location: location).map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        #expect(answers.count == 3)
        #expect(answers.first { $0["id"] == 1 }?["result"]?["protocolVersion"] == "2025-11-25")
        #expect(answers.first { $0["id"] == 2 }?["result"]?["tools"]?.array?.count == 7)
        #expect(answers.first { $0["id"] == nil }?["error"]?["code"] == -32700)
    }

    /// On a connection of 2025-03-26, a batch is answered as one array that holds the
    /// answers to its requests, and a batch of notifications alone is not answered.
    @Test(.timeLimit(.minutes(1))) func theSocketAnswersABatchAsOneArray() async throws {
        let (library, location) = try await makeLibrary()
        let lines = try await exchange([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#,
            #"[{"jsonrpc":"2.0","method":"notifications/initialized"}]"#,
            #"[{"jsonrpc":"2.0","id":2,"method":"tools/list"},{"jsonrpc":"2.0","method":"notifications/x"},{"jsonrpc":"2.0","id":3,"method":7},{"jsonrpc":"2.0","id":4,"method":"ping"}]"#,
        ], library: library, location: location)
        #expect(lines.count == 2)
        let batch = try #require(try lines.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }.first { $0.array != nil }?.array)
        #expect(batch.count == 3)
        #expect(batch.first { $0["id"] == 2 }?["result"]?["tools"]?.array?.count == 7)
        #expect(batch.first { $0["id"] == 3 }?["error"]?["code"] == -32600)
        #expect(batch.first { $0["id"] == 4 }?["result"] == [:])
    }

    /// A request's id is written back as it was written, whatever its size, so that the
    /// agent can match the answer to its request.
    @Test(.timeLimit(.minutes(1))) func requestIdentifiersComeBackAsTheyWereWritten() async throws {
        let (library, location) = try await makeLibrary()
        let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        let identifiers = ["9007199254740993", "9223372036854775807", "-9223372036854775808", "1.5", #""a\"b""#]
        let lines = try await exchange(identifiers.map {
            #"{"jsonrpc":"2.0","id":\#($0),"method":"tools/list","params":{\#(meta)}}"#
        }, library: library, location: location)
        #expect(lines.count == identifiers.count)
        for identifier in identifiers {
            #expect(lines.contains { $0.contains(#""id":\#(identifier),"#) }, "\(identifier)")
        }

        for text in ["9007199254740993", "-9223372036854775808", "0", "1.5", "1e+300"] {
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
            #expect(String(decoding: value.encoded(), as: UTF8.self) == text)
        }
        #expect(try JSONDecoder().decode(JSONValue.self, from: Data("9007199254740993".utf8)) == .integer(9_007_199_254_740_993))
        // A number past an integer's range is read, and a tool brings it into its own range.
        let results = await tools(library, location).call("search", arguments: ["query": "budget", "limit": .number(1e300)])
        #expect(results["isError"] == false)
        let past = try JSONDecoder().decode(JSONValue.self, from: Data("[18446744073709551617]".utf8))
        #expect(past.array?.first == .number(18_446_744_073_709_551_616.0))
    }
}
