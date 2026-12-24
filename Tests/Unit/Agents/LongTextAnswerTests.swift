import Foundation
import Testing
@testable import App

/// One text that is longer than an answer: every tool stays under the limit, says that the
/// text is not whole, and the rest is read on without loss.
@Suite(.temporaryFolder)
struct LongTextAnswerTests {
    enum Kind: String, CaseIterable { case title, address, selection, copied, speech }

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// A text in which no two parts are the same, so that one lost or given twice is noticed.
    private static func text(_ word: String, count: Int) -> String {
        // Each part has two characters or more.
        String((0..<count / 2).map { "\(word)\($0) " }.joined().prefix(count))
    }

    private func makeLibrary() async throws -> (library: Library, device: Int64) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "LongTextAnswerTests-\(UUID().uuidString)"))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        return (library, try await library.deviceID(identifier: "test-device", model: "Test"))
    }

    private func ask(_ library: Library, _ tool: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        let tools = AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: AgentExclusions(), scheme: "test-links"
        )
        let result = await tools.call(tool, arguments: arguments)
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        #expect(result["isError"] == false, "\(text.prefix(500))")
        #expect(try AnswerForm.faults(of: result, from: tool) == [])
        #expect(text.utf8.count <= AgentTools.answerLimit, "\(tool): \(text.utf8.count) bytes")
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// A minute with one window, its picture and one long text of a kind.
    private func makeMinute(with long: String, as kind: Kind) async throws -> Library {
        let (library, device) = try await makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "missing.mov", displayID: 1, width: 1000, height: 1000, startDate: start))
        try await library.insert(frontWindow(
            id: 131, bundleID: "editor", appName: "Editor", windowTitle: kind == .title ? long : "Plan", url: kind == .address ? long : nil,
            displayID: 1, startDate: date(0), endDate: date(60)
        ))
        try await library.insert(FrameRecord(id: 1, date: date(30), chunkID: 1, chunkIndex: 0, windowSpanID: 131))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "plover")]), forFrame: 1)
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        let value = String(decoding: JSONValue.object(["bundleID": "editor", "text": .string(long)]).encoded(), as: UTF8.self)
        switch kind {
        case .title, .address: break
        case .selection:
            try await library.insert(SpanRecord(
                kind: SelectionStateSource.kind, deviceID: device, startDate: date(20), endDate: date(40), resolution: 0, identifier: nil, value: value, source: "test"
            ))
        case .copied:
            try await library.insert(EventRecord(kind: "copied", deviceID: device, date: date(30), identifier: nil, value: value, source: "test"))
        case .speech:
            let begun = try await library.beginSound(.microphone, at: start)
            try await library.endSound(id: begun.id, at: date(60), byteCount: 1)
            try await library.prepareSpeech(for: testSpeechProvenance)
            let sound = try #require(try await library.soundAwaitingText(id: begun.id))
            #expect(try await library.setSpeech(
                [HeardSpeech(startDate: date(1), endDate: date(50), text: long)], in: 0..<Int(60 * Double(SoundTrack.sampleRate)), of: sound,
                deviceID: device, provenance: testSpeechProvenance, source: "test"
            ))
        }
        return library
    }

    /// The long text's record in the answer of `moment`, what is given of the text, and what
    /// is said of the rest.
    private func part(_ kind: Kind, of moment: JSONValue) throws -> (text: String, record: JSONValue, cut: String?) {
        if kind == .speech {
            // What was said is kept in passages, which are counted through.
            let sentence = try #require(moment["speech"]?.array?.first)
            let passages = try #require(sentence["text"]?["passages"]?.array)
            return (passages.compactMap { $0["text"]?.string }.joined(), sentence, sentence["text"]?["cut"]?.string)
        }
        let (record, text): (JSONValue?, JSONValue?) = switch kind {
        case .title: (moment["windows"]?.array?.first, moment["windows"]?.array?.first?["window"])
        case .address: (moment["windows"]?.array?.first, moment["windows"]?.array?.first?["url"])
        case .selection:
            { ($0, $0?["value"]?["text"]) }(moment["states"]?.array?.first { $0["kind"]?.string == SelectionStateSource.kind })
        case .copied: { ($0, $0?["value"]?["text"]) }(moment["events"]?.array?.first)
        case .speech: (nil, nil)
        }
        return (try #require(text?.string), try #require(record), record?["cut"]?.string)
    }

    /// Where a text goes on: the one named in the note of a record, or the only one of a reading.
    private func next(_ cut: String?, of name: String? = nil) throws -> Int? {
        let note = cut?.components(separatedBy: "; ").first { note in name.map { note.contains("\($0) (") } ?? true }
        guard let match = note?.firstMatch(of: #/textFrom (\d+)/#) else { return nil }
        return Int(match.1)
    }

    /// What is given of a text, without the sign that it goes on. No text here has one of its own.
    private func given(_ text: String) -> String { text.hasSuffix("…") ? String(text.dropLast()) : text }

    /// The whole text, as an agent reads it on through `moment`, from the part it has.
    private func readOn(_ kind: Kind, from link: JSONValue, after first: String = "", in library: Library) async throws -> String {
        var seen = first, from: Int? = first.count, count = 0
        while let start = from {
            let moment = try await ask(library, "moment", ["link": link, "textFrom": .integer(Int64(start))])
            let (text, _, cut) = try part(kind, of: moment)
            seen += given(text)
            from = try next(cut)
            if let from { #expect(from == seen.count) }
            count += 1
            try #require(count < 40)
        }
        return seen
    }

    @Test(.timeLimit(.minutes(3)), arguments: Kind.allCases, ["plover", "候鸟迁徙"])
    func aLongTextIsCutSaidAndReadOn(_ kind: Kind, _ word: String) async throws {
        // No more than so much is kept of a text that is selected or copied.
        let long = Self.text(word, count: kind == .selection || kind == .copied ? 20_000 : 48_000)
        let library = try await makeMinute(with: long, as: kind)
        #expect(try await readOn(kind, from: .string(LibraryLink.format(date(30))), in: library) == long)

        // The timeline says it too, and leads to the whole.
        let timeline = try await ask(library, "timeline", [
            "from": .string(LibraryLink.format(date(0))), "to": .string(LibraryLink.format(date(60))), "include": ["windows", "states", "events", "speech", "pictures"],
        ])
        let items = try #require(timeline["items"]?.array)
        #expect(timeline["truncated"] == nil && items.contains { $0["kind"] == "picture" } && items.contains { $0["kind"] == "window" })
        let item = try #require(items.first { item in
            switch kind {
            case .title, .address: item["kind"] == "window"
            case .selection: item["kind"]?.string == SelectionStateSource.kind
            case .copied: item["kind"] == "copied"
            case .speech: item["kind"]?.string == SpanRecord.speechKind
            }
        })
        // The lines that part the passages of what was said are counted there too.
        #expect(item["cut"]?.string?.contains(kind == .speech ? "characters" : "of \(long.count),") == true)
        let link = try #require(item["link"] ?? item["time"])
        let first: String
        switch kind {
        case .title: first = try #require(item["window"]?.string)
        case .address: first = try #require(item["url"]?.string)
        case .selection, .copied: first = try #require(item["value"]?["text"]?.string)
        // Read from its start, as the note says.
        case .speech: first = ""
        }
        let place = try next(item["cut"]?.string)
        #expect(place == (kind == .speech ? nil : given(first).count))
        #expect(try await readOn(kind, from: link, after: given(first), in: library) == long)
    }

    /// The span a link names is read on in its own place as well.
    @Test(.timeLimit(.minutes(1))) func theSpanALinkNamesIsReadOn() async throws {
        let long = Self.text("候鸟", count: 20_000)
        let library = try await makeMinute(with: long, as: .selection)
        let first = try await ask(library, "moment", ["link": .string(LibraryLink.format(date(30)))])
        let selection = try part(.selection, of: first).record
        let link = try #require(selection["link"])
        var seen = "", from: Int? = 0
        while let start = from {
            let moment = try await ask(library, "moment", ["link": link, "textFrom": .integer(Int64(start))])
            let span = try #require(moment["span"])
            seen += try #require(span["value"]?["text"]?.string).replacing("…", with: "")
            let last = start
            from = try next(span["cut"]?.string)
            try #require(from.map { $0 > last } ?? true)
        }
        #expect(seen == long)
    }

    /// A result says that its passage is a part, and the passage's link gives all of it.
    @Test(.timeLimit(.minutes(1)), arguments: ["plover", "候鸟迁徙"]) func aSearchResultLeadsToTheWholePassage(_ word: String) async throws {
        let long = Self.text(word, count: 48_000)
        let library = try await makeMinute(with: long, as: .speech)
        let found = try await ask(library, "search", ["query": .string(word)])
        let results = try #require(found["results"]?.array)
        let passage = try #require(results.first { $0["foundBy"] == "speech" }?["passage"])
        #expect(passage["cut"]?.string?.contains("characters") == true)
        let link = try #require(passage["link"])
        var seen = "", from: Int? = 0
        while let start = from {
            let moment = try await ask(library, "moment", ["link": link, "textFrom": .integer(Int64(start))])
            let whole = try #require(moment["passage"])
            let text = try #require(whole["text"]?.string)
            seen += given(text)
            let last = start
            from = try next(whole["cut"]?.string)
            try #require(from.map { $0 > last } ?? true)
        }
        // The passage as it is stored: the first of what was said.
        #expect(seen == TextReading(speech: long).passages.first?.text)
        #expect(passage["cut"]?.string?.contains("the text's \(seen.count) characters") == true)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [Kind.title, .address]) func aSearchResultWithALongWindowIsCut(_ kind: Kind) async throws {
        let library = try await makeMinute(with: Self.text("候鸟", count: 48_000), as: kind)
        let found = try await ask(library, "search", ["query": "plover"])
        let result = try #require(found["results"]?.array?.first)
        #expect(result["cut"]?.string?.contains("of 48000)") == true && result["passage"]?["cut"] == nil)
    }

    /// Each of two long texts says its own place to go on from.
    @Test(.timeLimit(.minutes(1)), arguments: ["window", "url"]) func twoLongTextsAreEachReadToTheirEnd(_ name: String) async throws {
        let texts = ["window": Self.text("标题", count: 48_000), "url": Self.text("page", count: 30_000)]
        let (library, _) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: texts["window"], url: texts["url"], displayID: 1, startDate: date(0), endDate: date(60)
        ))
        var from: Int? = 0, seen = "", count = 0
        while let start = from {
            let moment = try await ask(library, "moment", ["link": .string(LibraryLink.format(date(30))), "textFrom": .integer(Int64(start))])
            let window = try #require(moment["windows"]?.array?.first)
            let text = try #require(window[name]?.string)
            seen += given(text)
            from = try next(window["cut"]?.string, of: name)
            count += 1
            try #require(count < 40)
        }
        #expect(seen == texts[name] && count > 1)
    }

    /// Reading a long text on keeps what is shorter: the words said then, and what says when
    /// and of what a record is.
    @Test(.timeLimit(.minutes(1))) func readingOnKeepsWhatIsShorter() async throws {
        let library = try await makeMinute(with: "yes", as: .speech)
        for start in [2, 10_000] {
            let moment = try await ask(library, "moment", ["link": .string(LibraryLink.format(date(30))), "textFrom": .integer(Int64(start))])
            let (text, record, cut) = try part(.speech, of: moment)
            #expect(record["kind"]?.string == SpanRecord.speechKind && record["start"]?.string == AgentTools.format(date(1)))
            #expect(start == 2 ? text == "s" && cut == "Characters 3 to 3 of 3: the end of the text." : text == "yes" && cut == nil)
            let picture = moment["screens"]?.array?.first?["text"]?["passages"]?.array?.first?["text"]
            #expect(picture?.string == (start == 2 ? "over" : "plover"))
        }
    }

    private func copy(_ value: JSONValue, at seconds: TimeInterval, in library: Library, device: Int64) async throws {
        try await library.insert(EventRecord(
            kind: "copied", deviceID: device, date: date(seconds), identifier: nil, value: String(decoding: value.encoded(), as: UTF8.self), source: "test"
        ))
    }

    /// A thousand files copied at once are a long list of short texts.
    @Test(.timeLimit(.minutes(1))) func aLongListOfFilesIsReadOn() async throws {
        let (library, device) = try await makeLibrary()
        let files: [JSONValue] = (0..<1_000).map { ["path": .string("/Users/someone/Documents/Reports of the year/report-\($0).txt"), "name": .string("report-\($0).txt")] }
        try await copy(["types": ["public.file-url"], "files": .array(files)], at: 30, in: library, device: device)
        let period = try await ask(library, "timeline", ["from": .string(LibraryLink.format(date(0))), "to": .string(LibraryLink.format(date(60))), "include": ["events"]])
        let item = try #require(period["items"]?.array?.first)
        let time = try #require(item["time"])
        var seen = try #require(item["value"]?["files"]?.array)
        var from = try next(item["cut"]?.string), count = 0
        #expect(from == seen.count && seen.count > 10)
        while let start = from {
            let moment = try await ask(library, "moment", ["link": time, "textFrom": .integer(Int64(start))])
            let event = try #require(moment["events"]?.array?.first)
            seen += try #require(event["value"]?["files"]?.array)
            from = try next(event["cut"]?.string)
            count += 1
            try #require(count < 40)
        }
        #expect(seen == files)
    }

    /// All people of a group have the time of its last message: the next page begins among them.
    @Test(.timeLimit(.minutes(1))) func everyPersonOfALargeGroupIsListed() async throws {
        let (library, _) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "OTHER", model: "Test1,1")
        let handles = (0..<500).map { "person\($0)@example.com" }
        let message = InteractionValue(
            type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received", groupIdentifier: "group", isGroup: true,
            entities: [InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: handles[0], name: "Person", handleType: "email")]
                + handles.dropFirst().map { InteractionValue.Entity(role: "recipientHandles", type: "PersonHandle", identifier: $0, name: "Person", handleType: "email") }
        )
        try await library.insert(EventRecord(
            kind: SpanRecord.interactionKind, deviceID: device, date: start, identifier: "a", value: StateReading.encoded(message), source: "test"
        ))
        var arguments: [String: JSONValue]? = [:], seen: [String] = [], count = 0
        while let asked = arguments {
            let page = try await ask(library, "people", asked)
            seen += (page["people"]?.array ?? []).compactMap { $0["handles"]?.array?.first?["handle"]?.string }
            arguments = page["cut"]?.string?.firstMatch(of: #/before (\S+) and skip (\d+)/#).map { ["before": .string(String($0.1)), "skip": .integer(Int64($0.2) ?? 0)] }
            count += 1
            try #require(count < 20)
        }
        #expect(count > 2 && seen.count == Set(seen).count)
        // The library may take some of them for the user's own.
        #expect(seen.count >= 499 && Set(seen).isSubset(of: handles))
    }

    /// The time of an event is written up to a millisecond later than it is.
    @Test(.timeLimit(.minutes(1))) func aLongEventBetweenTwoMillisecondsIsReadOn() async throws {
        let (library, device) = try await makeLibrary()
        let long = Self.text("候鸟", count: 15_000)
        try await copy(["text": .string(long), "button": "left"], at: 30.000_001_5, in: library, device: device)
        let period = try await ask(library, "timeline", ["from": .string(LibraryLink.format(date(0))), "to": .string(LibraryLink.format(date(60))), "include": ["events"]])
        let time = try #require(period["items"]?.array?.first?["time"])
        #expect(try await readOn(.copied, from: time, in: library) == long)
        let moment = try await ask(library, "moment", ["link": time, "textFrom": 2])
        #expect(moment["events"]?.array?.first?["value"]?["button"] == "left")
    }

    /// Events of one time are not told apart by it: the long one is read on wherever it stands among them.
    @Test(.timeLimit(.minutes(1))) func aLongEventAmongOthersOfItsTimeIsReadOn() async throws {
        let (library, device) = try await makeLibrary()
        for index in 0..<6 { try await copy(["text": .string("short \(index)")], at: 30, in: library, device: device) }
        let long = Self.text("候鸟", count: 15_000)
        try await copy(["text": .string(long)], at: 30, in: library, device: device)
        var seen = "", from: Int? = 0, count = 0
        while let start = from {
            let moment = try await ask(library, "moment", ["link": .string(LibraryLink.format(date(30))), "textFrom": .integer(Int64(start))])
            let events = try #require(moment["events"]?.array)
            #expect(events.count == 7)
            let event = try #require(events.last)
            let text = try #require(event["value"]?["text"]?.string)
            seen += given(text)
            from = try next(event["cut"]?.string)
            count += 1
            try #require(count < 40)
        }
        #expect(seen == long)
    }

    /// More long texts of one time than a page holds do not come again at each asking.
    @Test(.timeLimit(.minutes(1))) func longEventsOfOneTimeDoNotStopTheTimeline() async throws {
        let (library, device) = try await makeLibrary()
        for index in 0..<9 { try await copy(["text": .string("\(index) " + Self.text("候鸟", count: 9_000))], at: 30, in: library, device: device) }
        try await copy(["text": "last"], at: 31, in: library, device: device)
        var from: String? = LibraryLink.format(date(0)), seen: Set<Substring> = [], count = 0
        while let start = from {
            let page = try await ask(library, "timeline", ["from": .string(start), "to": .string(LibraryLink.format(date(60))), "include": ["events"]])
            seen.formUnion((page["items"]?.array ?? []).compactMap { $0["value"]?["text"]?.string?.split(separator: " ").first })
            from = page["truncated"]?.string?.firstMatch(of: #/next at ([^ ]+):/#).map { String($0.1) }
            count += 1
            try #require(count < 5)
        }
        #expect(seen.count == 10)
    }

    /// An app's name can be as long as its maker likes. Its window has the same name.
    @Test(.timeLimit(.minutes(1))) func aLongNameOfAnAppIsCut() async throws {
        let (library, _) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: Self.text("候鸟", count: 48_000), windowTitle: "Plan", url: nil, displayID: 1, startDate: date(0), endDate: date(60)
        ))
        let answer = try await ask(library, "apps", [:])
        let apps = try #require(answer["apps"]?.array)
        #expect(apps.count == 1 && apps.first?["cut"]?.string?.hasSuffix("To read on, give this link to moment.") == true)
    }

    /// Many sentences around a moment: those nearest are given, and the answer says how many are not.
    @Test(.timeLimit(.minutes(1))) func muchSpeechAroundAMomentIsCut() async throws {
        let (library, device) = try await makeLibrary()
        let begun = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: begun.id, at: date(800), byteCount: 1)
        try await library.prepareSpeech(for: testSpeechProvenance)
        let sound = try #require(try await library.soundAwaitingText(id: begun.id))
        let words = (0..<200).map { HeardSpeech(startDate: date(Double($0) * 4), endDate: date(Double($0) * 4 + 3), text: "sentence \($0) " + String(repeating: "word ", count: 30)) }
        #expect(try await library.setSpeech(
            words, in: 0..<Int(800 * Double(SoundTrack.sampleRate)), of: sound, deviceID: device, provenance: testSpeechProvenance, source: "test"
        ))
        let moment = try await ask(library, "moment", ["link": .string(LibraryLink.format(date(401))), "around": 900])
        let given = try #require(moment["speech"]?.array)
        let said = try #require(moment["speechCut"]?.string)
        let left = try #require(said.split(separator: " ").first.flatMap { Int($0) })
        #expect(given.count + left == 200 && given.count > 5)
        #expect(given.contains { $0["start"]?.string == AgentTools.format(date(400)) })
    }

    /// A long sentence near the moment is cut to its share, and its own link reads it on.
    @Test(.timeLimit(.minutes(1))) func aLongSentenceNearAMomentIsReadOnByItsLink() async throws {
        let long = Self.text("候鸟", count: 20_000)
        let library = try await makeMinute(with: long, as: .speech)
        let moment = try await ask(library, "moment", ["link": .string(LibraryLink.format(date(55)))])
        let (text, record, cut) = try part(.speech, of: moment)
        #expect(text.count < 2_000 && cut?.contains("link of this sentence") == true)
        let link = try #require(record["link"])
        #expect(try next(cut) == given(text).count)
        #expect(try await readOn(.speech, from: link, after: given(text), in: library) == long)
    }

    /// The longest texts give way first, and what is said fits the text that is given.
    @Test func theLongestTextGivesWayFirst() throws {
        let record: JSONValue = ["link": .string(String(repeating: "l", count: 300)), "name": "short", "long": .string(Self.text("a", count: 5_000)), "list": [["text": .string(Self.text("b", count: 900))]]]
        let cut = LongTexts.shortened(record, toFit: 3_000, rest: .link)
        #expect(cut.encoded().count <= 3_000 && cut["name"] == "short" && cut["link"] == record["link"] && cut["list"] == record["list"])
        let given = try #require(cut["long"]?.string).count - 1
        #expect(cut["cut"]?.string == "Not whole here: long (characters 1 to \(given) of 5000, the next with textFrom \(given)). To read on, give this link to moment.")
        #expect(LongTexts.shortened(record, toFit: 10_000, rest: .link) == record)
        // From a place on: a text that ends before it stays whole.
        let rest = LongTexts.shortened(record, from: 4_000, to: 2_000, rest: .link)
        #expect(rest["list"] == record["list"] && rest["cut"]?.string == "Not whole here: long (characters 4001 to 5000 of 5000).")
    }
}
