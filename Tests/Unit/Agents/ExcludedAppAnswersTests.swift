import Foundation
import Testing
@testable import App

/// What an agent may learn of a moment while apps are excluded. Every way to the moment, a
/// search, a link, a person's name or a passage's dates, gives the same answer.
@Suite(.temporaryFolder)
struct ExcludedAppAnswersTests {
    private static let vault = "com.example.Vault"
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func makeLibrary() async throws -> (library: Library, device: Int64) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "ExcludedAppAnswersTests-\(UUID().uuidString)"))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        return (library, try await library.deviceID(identifier: "test-device", model: "Test"))
    }

    private func tools(_ library: Library, excluding excluded: Set<String>, spelling: SearchSpelling = .none) -> AgentTools {
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        return AgentTools(
            library: library, spelling: spelling, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links"
        )
    }

    private func answer(_ result: [String: JSONValue]) throws -> JSONValue {
        #expect(try AnswerForm.faults(of: result) == [])
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func times(_ query: String, in tools: AgentTools, _ arguments: [String: JSONValue] = [:]) async throws -> [String?] {
        let found = try await tools.search(arguments.merging(["query": .string(query)]) { $1 })
        return try #require(found["results"]?.array).map { $0["time"]?.string }
    }

    /// Records a movie of one picture for each time, each a window of its own in front.
    private func record(
        _ pictures: [(id: Int64, at: TimeInterval, until: TimeInterval)], movie: Int64 = 1, app: String = "com.example.Editor", title: String? = nil,
        in library: Library
    ) async throws {
        try await library.insert(ChunkRecord(
            id: movie, relativePath: "\(movie).mov", displayID: 1, width: 10, height: 10, startDate: date(pictures[0].at)
        ))
        for (index, picture) in pictures.enumerated() {
            try await library.insert(frontWindow(
                id: picture.id, bundleID: app, appName: "Editor", windowTitle: title, url: nil, displayID: 1,
                startDate: date(picture.at), endDate: date(picture.until)
            ))
            try await library.insert(FrameRecord(
                id: picture.id, date: date(picture.at), chunkID: movie, chunkIndex: index, windowSpanID: picture.id
            ))
        }
        try await library.sealChunk(id: movie, frameCount: pictures.count, byteCount: 1)
    }

    private func store(
        _ kind: String, from first: TimeInterval, to last: TimeInterval, resolution: TimeInterval = 0, value: some Encodable,
        text: TextReading? = nil, in library: Library, device: Int64
    ) async throws {
        _ = try await library.insert(SpanRecord(
            kind: kind, deviceID: device, startDate: date(first), endDate: date(last), resolution: resolution, identifier: nil,
            value: StateReading.encoded(value), source: "test"
        ), text: text)
    }

    private func showVault(from first: TimeInterval, to last: TimeInterval, in library: Library, device: Int64) async throws {
        try await store(SpanRecord.windowKind, from: first, to: last, value: WindowValue(
            bundleID: Self.vault, applicationName: "Vault", title: nil, url: nil, displayID: 1, frame: nil, isFront: false
        ), in: library, device: device)
    }

    // MARK: Speech

    /// The microphone names no app. While an excluded app used a microphone or played sound,
    /// what it heard can be of that app, and playback keeps it silent.
    @Test(.timeLimit(.minutes(1)), arguments: [SoundTrack.microphone, .mixed], [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind])
    func speechOfTheRoomIsHiddenWhileAnExcludedAppUsedSound(track: SoundTrack, use: String) async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        let sound = try await library.beginSound(track, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([
            HeardSpeech(startDate: date(10), endDate: date(12), text: "lighthouse"),
            HeardSpeech(startDate: date(25), endDate: date(27), text: "lantern"),
            HeardSpeech(startDate: date(40), endDate: date(42), text: "harbor"),
        ], forSound: sound.id, deviceID: device)
        // The use is known to within four seconds, which the second sentence lies in.
        try await store(use, from: 30, to: 45, resolution: 4, value: ["bundleID": " com.example.VAULT"], in: library, device: device)

        let open = tools(library, excluding: []), closed = tools(library, excluding: [Self.vault])
        for (word, seconds, isGiven) in [("lighthouse", 10.0, true), ("lantern", 25, false), ("harbor", 40, false)] {
            let time = AgentTools.format(date(seconds))
            #expect(try await times(word, in: open) == [time])
            #expect(try await times(word, in: closed) == (isGiven ? [time] : []), "\(word)")
            let span = try #require(try await library.spans(from: date(seconds), to: date(seconds), kinds: [SpanRecord.speechKind]).first)
            let passage = try #require(try await open.search(["query": .string(word)])["results"]?.array?.first?["passage"]?["link"])
            for link in [passage, .string(LibraryLink.span(span.uuid).url(scheme: "test-links").absoluteString)] {
                for tool in ["moment", "moment_image"] {
                    let refusal = await closed.call(tool, arguments: ["link": link])["content"]?.array?.first?["text"]?.string
                    #expect((refusal == "Nothing in the library has this link any more.") == !isGiven, "\(word) \(tool)")
                }
                #expect(await open.call("moment", arguments: ["link": link])["isError"] == false)
            }
        }
        let moment = try answer(await closed.call("moment", arguments: ["link": .string(LibraryLink.format(date(26)))]))
        #expect(moment["speech"]?.array?.compactMap { $0["start"]?.string } == [AgentTools.format(date(10))])
        #expect(moment["states"]?.array?.contains { $0["kind"] == .string(SpanRecord.speechKind) } == false)
    }

    /// A moment gives complete sentences, also one that only begins within its reach. The
    /// excluded app's use of sound can begin after that reach and still touch the sentence.
    @Test(.timeLimit(.minutes(1))) func aSentenceIsJudgedToItsEnd() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(40), endDate: date(43), text: "harbor")], forSound: sound.id, deviceID: device)
        let moment: [String: JSONValue] = ["link": .string(LibraryLink.format(date(10.5)))]
        let closed = tools(library, excluding: [Self.vault])
        #expect(try answer(await closed.call("moment", arguments: moment))["speech"]?.array?.count == 1)
        try await store(AudioStateSource.inputUseKind, from: 42, to: 60, resolution: 1, value: ["bundleID": Self.vault], in: library, device: device)
        #expect(try answer(await closed.call("moment", arguments: moment))["speech"] == [])
        #expect(try answer(await tools(library, excluding: []).call("moment", arguments: moment))["speech"]?.array?.count == 1)
    }

    /// The timeline gives a sentence by its identity and time. That is as hidden as its words,
    /// and it is not counted either.
    @Test(.timeLimit(.minutes(1))) func theTimelineGivesNoHiddenSentence() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        for (track, seconds) in [(SoundTrack.microphone, [10.0, 25]), (.application(Self.vault), [30]), (.application("com.example.Player"), [32])] {
            let sound = try await library.beginSound(track, at: start)
            try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
            try await library.storeTestSpeech(
                seconds.map { HeardSpeech(startDate: date($0), endDate: date($0 + 2), text: "lighthouse") }, forSound: sound.id, deviceID: device
            )
        }
        try await store(AudioStateSource.outputUseKind, from: 26, to: 45, value: ["bundleID": Self.vault], in: library, device: device)
        func starts(_ tools: AgentTools, limit: Int = 500) async throws -> (all: [String?], times: [String?], rest: String?) {
            let found = try await tools.timeline([
                "from": .string(AgentTools.format(date(0))), "to": .string(AgentTools.format(date(40))), "include": ["speech"], "limit": .number(Double(limit)),
            ])
            let items = try #require(found["items"]?.array)
            return (items.map { $0["start"]?.string }, items.filter { $0["kind"] != "sound" }.map { $0["start"]?.string }, found["truncated"]?.string)
        }
        #expect(try await starts(tools(library, excluding: [])).times.count == 4)
        let closed = tools(library, excluding: [Self.vault])
        #expect(try await starts(closed).times == [10, 32].map { AgentTools.format(date($0)) })
        // A list that was cut names the time of the next item that is given, never of a hidden one.
        let given = try await starts(closed).all
        for limit in 1..<given.count {
            let next = try #require(given[limit])
            #expect(try await starts(closed, limit: limit).rest?.contains("the next at \(next): ") == true)
        }
    }

    /// The track of another app holds that app alone.
    @Test(.timeLimit(.minutes(1))) func anotherAppsSpeechIsGivenWhileAnExcludedAppUsedSound() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        let sound = try await library.beginSound(.application("com.example.Player"), at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(40), endDate: date(42), text: "harbor")], forSound: sound.id, deviceID: device)
        try await store(AudioStateSource.outputUseKind, from: 30, to: 45, value: ["bundleID": Self.vault], in: library, device: device)
        let closed = tools(library, excluding: [Self.vault])
        #expect(try await times("harbor", in: closed) == [AgentTools.format(date(40))])
        let moment = try answer(await closed.call("moment", arguments: ["link": .string(LibraryLink.format(date(41)))]))
        #expect(moment["speech"]?.array?.count == 1)
    }

    /// Both sentences are of one visit, so search shows one result for them.
    @Test(.timeLimit(.minutes(1))) func aHiddenSentenceHidesNoOtherOfItsVisit() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([
            HeardSpeech(startDate: date(10), endDate: date(12), text: "harbor lights"),
            HeardSpeech(startDate: date(40), endDate: date(42), text: "harbor traffic"),
        ], forSound: sound.id, deviceID: device)
        #expect(try await library.search(SearchQuery(text: "harbor")).map(\.others.count) == [1])
        for (from, given) in [(8.0, 40.0), (38, 10)] {
            let app = "com.example.App\(Int(from))"
            try await store(AudioStateSource.inputUseKind, from: from, to: from + 5, value: ["bundleID": app], in: library, device: device)
            #expect(try await times("harbor", in: tools(library, excluding: [app])) == [AgentTools.format(date(given))])
        }
    }

    /// Sentences of one visit match, and the library gives no more moments than were asked
    /// for. The only one that may be given is the last of them, and it is found at any limit.
    @Test(.timeLimit(.minutes(1))) func theOnlyPermittedSentenceIsFoundAtAnyLimit() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 400)], in: library)
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(400), byteCount: 1)
        // The shorter the sentence, the better it matches.
        try await library.storeTestSpeech((0..<12).map { index in
            HeardSpeech(
                startDate: date(Double(index) * 30), endDate: date(Double(index) * 30 + 4),
                text: "harbor" + (0...index).map { " word\(index)x\($0)" }.joined()
            )
        }, forSound: sound.id, deviceID: device)
        try await store(AudioStateSource.inputUseKind, from: 0, to: 320, value: ["bundleID": Self.vault], in: library, device: device)
        let closed = tools(library, excluding: [Self.vault])
        for limit in [1, 2, 20] as [Int64] {
            #expect(try await times("harbor", in: closed, ["limit": .integer(limit)]) == [AgentTools.format(date(330))], "\(limit)")
        }
        #expect(try await times("harbor", in: tools(library, excluding: []), ["limit": 1]) == [AgentTools.format(date(0))])
    }

    /// What is hidden takes no place of what may be given: another visit, or another moment of
    /// its own visit.
    @Test(.timeLimit(.minutes(1))) func whatIsHiddenTakesNoPlaceInTheResults() async throws {
        let (library, device) = try await makeLibrary()
        for id in 1...3 as ClosedRange<Int64> {
            let first = Double(id - 1) * 30
            try await record([(id, first, first + 30)], movie: id, app: "com.example.App\(id)", title: "Window \(id)", in: library)
        }
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(90), byteCount: 1)
        try await library.storeTestSpeech([5, 35, 45, 65].map {
            HeardSpeech(startDate: date($0), endDate: date($0 + 2), text: "harbor \(Int($0))")
        }, forSound: sound.id, deviceID: device)
        for hidden in [5.0, 35, 45, 65] {
            let app = "com.example.Hidden\(Int(hidden))"
            try await store(AudioStateSource.inputUseKind, from: hidden, to: hidden + 1, value: ["bundleID": app], in: library, device: device)
            let closed = tools(library, excluding: [app])
            let all = try await times("harbor", in: closed)
            #expect(all.count == (hidden == 5 || hidden == 65 ? 2 : 3) && !all.contains(AgentTools.format(date(hidden))))
            for limit in 1...3 {
                #expect(try await times("harbor", in: closed, ["limit": .integer(Int64(limit))]) == Array(all.prefix(limit)), "\(hidden) \(limit)")
            }
        }
    }

    /// The sentence was transcribed again after the search: its row can hold other words, which
    /// may be given where the first ones may not.
    @Test(.timeLimit(.minutes(1))) func aResultIsGivenOnlyWithWhatItsSentenceSaysNow() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 60)], in: library)
        try await store(AudioStateSource.inputUseKind, from: 13, to: 20, value: ["bundleID": Self.vault], in: library, device: device)
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(10), endDate: date(14), text: "harbor secret")], forSound: sound.id, deviceID: device)
        let old = try #require(try await library.search(SearchQuery(text: "harbor")).first)
        #expect(old.passageID != nil)
        let isReplaced = try await library.setSpeech(
            [HeardSpeech(startDate: date(10), endDate: date(11), text: "lantern")], in: 0..<60 * SoundTrack.sampleRate, of: sound, deviceID: device,
            provenance: testSpeechProvenance, source: "test"
        )
        #expect(isReplaced)
        let new = try #require(try await library.search(SearchQuery(text: "lantern")).first)
        // The row is the same one.
        #expect(new.id == old.id)
        let gate = Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) { AgentGate() }
        let given = try await library.read { library in
            (try gate.pass([old], limit: 1, in: library).count, try gate.pass([new], limit: 1, in: library).count)
        }
        #expect(given == (0, 1))
    }

    // MARK: Passages

    /// The passage was shown too, and leads there when its last sentence is hidden. Its times
    /// count what may be given.
    @Test(.timeLimit(.minutes(1))) func theTimesOfASpokenPassageCountNoHiddenSentence() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 20), (2, 20, 100)], in: library)
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "harbor")]), forFrame: 1)
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(40), endDate: date(42), text: "harbor")], forSound: sound.id, deviceID: device)
        let open = tools(library, excluding: [])
        let link = try #require(try await open.search(["query": "harbor"])["results"]?.array?.first?["passage"]?["link"])
        let whole = try answer(await open.call("moment", arguments: ["link": link]))
        #expect(whole["passage"]?["first"]?.string == AgentTools.format(date(0)))
        #expect(whole["passage"]?["last"]?.string == AgentTools.format(date(40)))

        let closed = tools(library, excluding: [Self.vault])
        for seconds in [40.0, 0] {
            let moment = try answer(await closed.call("moment", arguments: ["link": link]))
            #expect(moment["time"]?.string == AgentTools.format(date(seconds)))
            #expect(moment["passage"]?["first"]?.string == AgentTools.format(date(0)))
            #expect(moment["passage"]?["last"]?.string == AgentTools.format(date(seconds)))
            try await store(AudioStateSource.inputUseKind, from: 39, to: 43, value: ["bundleID": Self.vault], in: library, device: device)
        }
    }

    // MARK: After a deletion

    /// Deleting old recordings keeps a picture and a sentence from just after, and the sounds
    /// that hold the excluded app's use of sound keep that use. Agents get no picture, and no
    /// speech of the microphones or of every app together, until a minute after the time up to
    /// which recordings were deleted: only an app's own track says whose it is.
    @Test(.timeLimit(.minutes(1))) func noPictureOrSpeechOfTheRoomIsGivenFromBeforeTheLogIsComplete() async throws {
        let (library, device) = try await makeLibrary()
        for (id, first, until) in [(Int64(1), 0.0, 44.0), (2, 44, 150), (3, 150, 250)] {
            try await record([(id, first, until)], movie: id, title: "Window \(id)", in: library)
            try await library.setReading(
                TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "picture \(id)"), .init(part: .frontWindow, text: "shown")]),
                forFrame: id
            )
        }
        for (track, words) in [(SoundTrack.microphone, "harbor"), (.mixed, "lantern"), (.application("com.example.Player"), "ferry")] {
            let sound = try await library.beginSound(track, at: start)
            try await library.endSound(id: sound.id, at: date(200), byteCount: 1)
            try await library.storeTestSpeech([40, 101, 160].map {
                HeardSpeech(startDate: date($0), endDate: date($0 + 4), text: "\(words) \(Int($0))")
            }, forSound: sound.id, deviceID: device)
        }
        try await store(AudioStateSource.outputUseKind, from: 39, to: 42, value: ["bundleID": Self.vault], in: library, device: device)
        let open = tools(library, excluding: []), closed = tools(library, excluding: [Self.vault])
        func passage(_ words: String) async throws -> [String: JSONValue] {
            ["link": try #require(try await open.search(["query": .string(words)])["results"]?.array?.first?["passage"]?["link"])]
        }
        let shown = try await passage("shown"), old = try await passage("picture 2"), new = try await passage("picture 3")
        #expect(try answer(await closed.call("moment", arguments: shown))["passage"]?["first"]?.string == AgentTools.format(date(0)))

        let deletion = await library.purge(before: date(43))
        try deletion.requireComplete()
        // The sounds are cut at the date: the use of sound before it goes, and so does the
        // sentence across it.
        #expect(try await library.spans(from: date(0), to: date(200), kinds: [AudioStateSource.outputUseKind]).isEmpty)
        func moment(_ tools: AgentTools, _ seconds: Double) async throws -> JSONValue {
            try answer(await tools.call("moment", arguments: ["link": .string(LibraryLink.format(date(seconds)))]))
        }
        // Until a minute after the time up to which recordings were deleted: 103 seconds.
        for (seconds, speech, picture) in [(44.0, [], nil), (102, [101], nil), (161, [160, 160, 160], 150.0)] as [(Double, [Double], Double?)] {
            let found = try await moment(closed, seconds)
            #expect(found["speech"]?.array?.compactMap { $0["start"]?.string } == speech.map { AgentTools.format(date($0)) })
            #expect(found["screens"]?.array?.first?["time"]?.string == picture.map { AgentTools.format(date($0)) })
            if picture == nil { #expect(found["screensNote"] == "No picture of the screen is held for this moment.") }
            #expect(found["windows"]?.array?.count == 1)
            // An agent with no excluded app is answered the same: it cannot tell whether any is.
            #expect(try await moment(open, seconds) == found)
        }
        for words in ["harbor", "lantern"] {
            // Only the sentence of an app's own track is given from before then, with no picture.
            let found = try #require(try await closed.search(["query": .string("\(words) 101")])["results"]?.array)
            #expect(found.contains { $0["passage"]?["text"] == "ferry 101" })
            for result in found where result["time"]?.string != AgentTools.format(date(160)) {
                #expect(result["passage"]?["text"] == "ferry 101" && result["app"] == nil && result["window"] == nil)
            }
            #expect(try await times(words, in: open) == times(words, in: closed))
        }
        // What the second picture shows is not told. Its window's title is, as the moment tells it.
        let near = try await closed.search(["query": "picture 2"])
        #expect(try await open.search(["query": "picture 2"]) == near)
        let texts = try #require(near["results"]?.array).map { $0["passage"]?["text"]?.string }
        #expect(texts.count == 2 && Set(texts) == [nil, "picture 3"])
        let picture = await closed.call("moment_image", arguments: ["link": .string(LibraryLink.format(date(50)))])
        #expect(picture["content"]?.array?.first?["text"] == "No picture of the screen is held for this moment.")

        // A passage of such a picture is not known. One that a later picture shows too is
        // first there.
        #expect(await closed.call("moment", arguments: old)["content"]?.array?.first?["text"] == "Nothing in the library has this link any more.")
        #expect(try answer(await closed.call("moment", arguments: new))["passage"]?["first"]?.string == AgentTools.format(date(150)))
        let both = try answer(await closed.call("moment", arguments: shown))
        #expect(both["time"]?.string == AgentTools.format(date(150)))
        #expect(both["passage"]?["first"]?.string == AgentTools.format(date(150)))
        #expect(try answer(await open.call("moment", arguments: shown))["passage"]?["first"]?.string == AgentTools.format(date(150)))
    }

    // MARK: Windows

    /// The window is of a permitted app, and its picture shows an excluded window behind it.
    /// The window is given, and no picture.
    @Test(.timeLimit(.minutes(1))) func aLinkToAWindowGivesItWithoutAHiddenPicture() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 60)], in: library)
        try await showVault(from: 0, to: 10, in: library, device: device)
        let window = try #require(try await library.spans(from: date(20), to: date(20), kinds: [SpanRecord.windowKind]).first)
        let closed = tools(library, excluding: [Self.vault])
        let link = JSONValue.string(LibraryLink.span(window.uuid).url(scheme: "test-links").absoluteString)
        let moment = try answer(await closed.call("moment", arguments: ["link": link]))
        #expect(moment["span"]?["bundleID"] == "com.example.Editor")
        #expect(moment["screensNote"] == "No picture of the screen is held for this moment.")
        let refused = await closed.call("moment_image", arguments: ["link": link])
        #expect(refused["isError"] == true && refused["content"]?.array?.count == 1)
        #expect(refused["content"]?.array?.first?["text"] == "No picture of the screen is held for this moment.")
    }

    /// The excluded app's visit has no picture, so its moment would be the picture before it,
    /// which shows another app.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aSiteAPageAndAFileOfAnExcludedAppAreUnknown(hasPicture: Bool) async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 30)], in: library)
        func visit(_ app: String, _ site: String, from first: TimeInterval) async throws -> Int64 {
            try await library.insert(SpanRecord(
                kind: SpanRecord.windowKind, deviceID: device, startDate: date(first), endDate: date(first + 5), resolution: 0, identifier: nil,
                value: StateReading.encoded(WindowValue(
                    bundleID: app, applicationName: "App", title: "harbor", url: "https://\(site)/page",
                    document: "/tmp/\(site)", displayID: 1, frame: nil, isFront: true
                )), source: "test"
            ))
        }
        _ = try await visit("com.example.Browser", "shared.test", from: 32)
        let hidden = [try await visit(Self.vault, "only-hidden.test", from: 40), try await visit(Self.vault, "shared.test", from: 50)]
        if hasPicture {
            try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(40)))
            for (index, window) in hidden.enumerated() {
                try await library.insert(FrameRecord(
                    id: Int64(index) + 2, date: date(40 + Double(index) * 10), chunkID: 2, chunkIndex: index, windowSpanID: window
                ))
            }
            try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        }
        let open = tools(library, excluding: []), closed = tools(library, excluding: [Self.vault])
        func links(_ site: String) -> [JSONValue] {
            [LibraryLink.site(host: site), .page(address: "https://\(site)/page"), .file(path: "/tmp/\(site)")].map {
                .string($0.url(scheme: "test-links").absoluteString)
            }
        }
        for tool in ["moment", "moment_image"] {
            for (link, unknown) in zip(links("only-hidden.test"), links("never.test")) {
                let refusal = await closed.call(tool, arguments: ["link": link])
                #expect(refusal["content"]?.array?.first?["text"] == "Nothing in the library has this link any more.")
                #expect(await closed.call(tool, arguments: ["link": unknown]) == refusal)
            }
        }
        for link in links("only-hidden.test") { #expect(await open.call("moment", arguments: ["link": link])["isError"] == false) }
        // The other app's visit is still found, at its own last moment that a link keeps.
        for link in links("shared.test") {
            let moment = try answer(await closed.call("moment", arguments: ["link": link]))
            let time = try #require(moment["time"]?.string.flatMap { LibraryLink.date(from: $0) })
            #expect(time >= date(36.998) && time < date(37))
        }
    }

    // MARK: The app of a record

    /// A Focus has an identifier of its own, which can be the same text as an app's. A use of
    /// sound is of its process only when it names no other app, and a blank name is none.
    @Test(.timeLimit(.minutes(1))) func onlyWhatNamesAnAppIsOfThatApp() async throws {
        let use = AudioStateSource.inputUseKind
        let records = [
            (SpanRecord.focusKind, Self.vault, "{}", true), (SpanRecord.nowPlayingKind, Self.vault, #"{"bundleID":"com.example.Player"}"#, true),
            (EventRecord.notificationKind, Self.vault, "{}", true), (ActivityController.applicationLaunchedKind, Self.vault, "{}", false),
            (SpanRecord.appFocusKind, " COM.Example.Vault\n", #"{"focusType":"App"}"#, false),
            (use, Self.vault, "{}", false), (use, Self.vault, #"{"bundleID":" "}"#, false), (use, Self.vault, #"{"bundleID":null}"#, false),
            (use, Self.vault, #"{"bundleID":"com.example.Player"}"#, true),
            (use, "com.example.engine", #"{"bundleID":" COM.Example.Vault "}"#, false),
            (SpanRecord.nowPlayingKind, "1", #"{"bundleID":"com.apple.WebKit.GPU","parentBundleID":" COM.Example.Vault "}"#, false),
            (SpanRecord.nowPlayingKind, "1", #"{"parts":[{"bundleID":"com.example.vault"}]}"#, false),
            (InputEventRecorder.typedTextKind, Self.vault, #"{"text":"typed"}"#, true),
        ]
        for (kind, identifier, value, isGiven) in records {
            for excluded in [ExcludedApps([Self.vault]), .none] {
                #expect(RecordedApp.isExcluded(kind: kind, identifier: identifier, value: value, by: excluded) == (!isGiven && excluded != .none), "\(kind) \(value)")
            }
        }
    }

    /// An older version stored the process that used a microphone and no app.
    @Test(.timeLimit(.minutes(1)), arguments: ["{}", #"{"bundleID":" "}"#])
    func aSoundUseThatNamesOnlyItsProcessHidesSpeech(value: String) async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(40), endDate: date(42), text: "harbor")], forSound: sound.id, deviceID: device)
        #expect(try await times("harbor", in: tools(library, excluding: [Self.vault])).count == 1)
        try await library.insert(SpanRecord(
            kind: AudioStateSource.inputUseKind, deviceID: device, startDate: date(30), endDate: date(45), resolution: 0, identifier: Self.vault,
            value: value, source: "test"
        ))
        #expect(try await times("harbor", in: tools(library, excluding: [Self.vault])) == [])
    }

    /// A process of an excluded app used sound for another app. The record is of the other app,
    /// and says what the excluded one did.
    @Test(.timeLimit(.minutes(1))) func anExcludedProcessThatWorksForAnotherAppIsNotNamed() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        let use = try #require(try await library.insert(SpanRecord(
            kind: AudioStateSource.outputUseKind, deviceID: device, startDate: date(30), endDate: date(45), resolution: 0, identifier: Self.vault,
            value: #"{"bundleID":"com.example.Player","name":"Vault Helper"}"#, source: "test"
        )) as Int64?)
        let span = try #require(try await library.spans(from: date(31), to: date(31), kinds: [AudioStateSource.outputUseKind]).first { $0.id == use })
        let asked: [(String, [String: JSONValue])] = [
            ("moment", ["link": .string(LibraryLink.format(date(31)))]),
            ("moment", ["link": .string(LibraryLink.span(span.uuid).url(scheme: "test-links").absoluteString)]),
            ("timeline", ["from": .string(AgentTools.format(date(0))), "to": .string(AgentTools.format(date(60))), "include": ["states"]]),
        ]
        for (tool, arguments) in asked {
            let open = await tools(library, excluding: []).call(tool, arguments: arguments)["content"]?.array?.first?["text"]?.string
            let closed = await tools(library, excluding: [Self.vault]).call(tool, arguments: arguments)["content"]?.array?.first?["text"]?.string
            #expect(open?.contains("Vault") == true)
            #expect(closed?.localizedCaseInsensitiveContains("vault") == false)
        }
    }

    // MARK: As if never recorded

    /// The two windows share a description. Only one of them gave it the name Vault.
    @Test(.timeLimit(.minutes(1))) func anExcludedAppsNameFindsNothingAndCorrectsNoSpelling() async throws {
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 30)], title: "Budget", in: library)
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "rent")]), forFrame: 1)
        try await library.addMarker(at: date(1))
        // A false match for both words would suppress the other match for rent.
        try await record([(2, 30, 40)], movie: 2, title: "Rent", in: library)
        let spelling = SearchSpelling { word in word == "vualt" ? .init(correction: "vault") : nil }
        let closed = tools(library, excluding: [Self.vault], spelling: spelling)
        let before = try await closed.search(["query": "vault rent"])
        try await store(SpanRecord.windowKind, from: 40, to: 60, value: WindowValue(
            bundleID: Self.vault, applicationName: "Vault", title: "Budget", displayID: 1, isFront: true
        ), in: library, device: device)
        for word in ["vault", "vau", "vualt"] {
            #expect(try await closed.search(["query": .string(word)]) == ["results": []])
        }
        #expect(try await closed.search(["query": "vualt", "apps": ["Unknown"]]) == ["results": []])
        #expect(try await closed.search(["query": "vault rent"]) == before)
        #expect(try await times("vault", in: closed, ["markers": true]) == [])
        #expect(try await times("editor rent", in: closed, ["markers": true]) == [AgentTools.format(date(1))])
        let open = tools(library, excluding: [], spelling: spelling)
        #expect(try await open.search(["query": "vualt"])["correction"]?["added"] == "vault")
        #expect(try await library.search(SearchQuery(text: "vault rent")).compactMap(\.frame?.id) == [1])
    }

    /// An excluded app, and a site that only it showed, are answered as those never recorded.
    @Test(.timeLimit(.minutes(1))) func anExcludedAppIsAnsweredAsOneNeverRecorded() async throws {
        let (library, _) = try await makeLibrary()
        try await record([(1, 0, 20)], in: library)
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(20)))
        for (id, app) in [(Int64(2), "Vault"), (3, "Browser")] {
            try await library.insert(frontWindow(
                id: id, bundleID: "com.example.\(app)", appName: app, windowTitle: "harbor", url: "https://\(app.lowercased()).example.com/page",
                displayID: 1, startDate: date(Double(id) * 10), endDate: date(Double(id) * 10 + 5)
            ))
            try await library.insert(FrameRecord(id: id, date: date(Double(id) * 10), chunkID: 2, chunkIndex: Int(id) - 2, windowSpanID: id))
        }
        try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        let open = tools(library, excluding: []), closed = tools(library, excluding: [Self.vault])
        let others: [[String: JSONValue]] = [
            [:], ["query": "harbor"], ["query": "harbor", "from": "yesterday"], ["people": ["nobody@example.com"]], ["markers": true],
            ["apps": ["Browser"]], ["sites": ["browser.example.com"]],
        ]
        for other in others {
            for (key, excluded, unknown) in [
                ("apps", "Vault", "Nowhere"), ("apps", Self.vault, "com.example.Nowhere"), ("sites", "vault.example.com", "nowhere.example.com"),
            ] {
                func ask(_ name: String) async -> [String: JSONValue] {
                    var arguments = other
                    arguments[key] = .array((other[key]?.array ?? []) + [.string(name)])
                    return await closed.call("search", arguments: arguments)
                }
                #expect(await ask(excluded) == ask(unknown), "\(other) \(key) \(excluded)")
            }
        }
        for name in ["Nowhere", "Vault"] {
            #expect(try answer(await closed.call("search", arguments: ["apps": [.string(name)]])) == ["results": []])
        }
        #expect(try await open.search(["apps": ["Vault"]])["results"]?.array?.count == 1)
        // A site is looked for in the same way whether it was recorded or not, so a fault of
        // the library does not tell the two apart.
        try await library.close()
        let fault = await closed.call("search", arguments: ["query": "harbor", "sites": ["nowhere.example.com"]])
        #expect(fault["isError"] == true)
        #expect(await closed.call("search", arguments: ["query": "harbor", "sites": ["vault.example.com"]]) == fault)
    }

    /// The first recording can be of an excluded app.
    @Test(.timeLimit(.minutes(1))) func theStartOfTheRecordingsIsNotTold() async throws {
        let (library, _) = try await makeLibrary()
        let closed = tools(library, excluding: [Self.vault])
        let empty = closed.instructions()
        try await record([(1, 0, 20)], app: Self.vault, in: library)
        #expect(closed.instructions() == empty)
    }

    // MARK: The user's own answers

    /// What an agent asks, and which apps are excluded, changes neither what the user's search,
    /// timeline and playback give nor the statements they run.
    @Test(.timeLimit(.minutes(1))) func anAgentChangesNothingOfTheUsersOwnAnswers() async throws {
        struct Answers: Equatable {
            var results: [SearchResult.ID], dates: [Date], speech: [UUID], sounds: [Int64], last: Date?
        }
        func ask(_ library: Library) async throws -> Answers {
            let found = try await library.search(SearchQuery(text: "harbor")) + library.search(SearchQuery(text: "", isLimitedToMarked: true))
            let moment = try await library.moment(at: date(41))
            let passage = try #require(found.compactMap(\.passageID).first)
            let hash = try #require(try await library.passageHashes(identifiers: [passage])[passage])
            return Answers(
                results: found.map(\.id), dates: found.map(\.date), speech: moment.speech.map(\.span.uuid),
                sounds: try await library.sounds(from: start, to: date(60)).map(\.id), last: try await library.date(of: .passage(hash))
            )
        }
        let (library, device) = try await makeLibrary()
        try await record([(1, 0, 100)], in: library)
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: date(60), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(40), endDate: date(42), text: "harbor")], forSound: sound.id, deviceID: device)
        try await store(AudioStateSource.inputUseKind, from: 30, to: 45, value: ["bundleID": Self.vault], in: library, device: device)
        try await library.addMarker(at: date(41))

        let before = try await ask(library)
        #expect(before.results.contains { if case .speech = $0 { true } else { false } } && before.speech.count == 1)
        let own = try await library.preparedStatements()
        let closed = tools(library, excluding: [Self.vault])
        for (tool, arguments) in [
            ("search", ["query": "harbor"]), ("moment", ["link": .string(LibraryLink.format(date(41)))]), ("apps", [:]), ("devices", [:]),
            ("timeline", ["from": .string(AgentTools.format(date(0))), "to": .string(AgentTools.format(date(60))), "include": ["speech"]]),
        ] as [(String, [String: JSONValue])] {
            #expect(await closed.call(tool, arguments: arguments)["isError"] == false)
        }
        let withAgent = try await library.preparedStatements()
        #expect(withAgent.isStrictSuperset(of: own))
        #expect(try await ask(library) == before)
        #expect(try await library.preparedStatements() == withAgent)
    }
}
