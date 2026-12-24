import CoreGraphics
import Foundation
import Testing
@testable import App

/// What an agent is told of a moment and of a period: the picture of a moment just past,
/// the words said, the sound that waits to be transcribed, and why nothing was recorded.
@Suite(.temporaryFolder)
struct AgentMomentTests {
    private static let vault = "com.example.Vault"
    private static let player = "com.example.Player"
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func makeLibrary() async throws -> (library: Library, device: Int64) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentMomentTests-\(UUID().uuidString)"))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        return (library, try await library.deviceID(identifier: "test-device", model: "Test"))
    }

    private func tools(
        _ library: Library, excluding excluded: Set<String> = [], finishPictures: @escaping @Sendable (Date) async -> Void = { _ in }
    ) -> AgentTools {
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        return AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links", finishPictures: finishPictures
        )
    }

    private func ask(_ tools: AgentTools, _ tool: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        let result = await tools.call(tool, arguments: arguments)
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        #expect(result["isError"] == false, "\(text)")
        #expect(try AnswerForm.faults(of: result, from: tool) == [])
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func moment(_ tools: AgentTools, at seconds: TimeInterval) async throws -> JSONValue {
        try await ask(tools, "moment", ["link": .string(LibraryLink.format(date(seconds)))])
    }

    private func timeline(_ tools: AgentTools, from first: TimeInterval, to last: TimeInterval, _ include: [JSONValue]? = nil) async throws -> [JSONValue] {
        var arguments: [String: JSONValue] = ["from": .string(LibraryLink.format(date(first))), "to": .string(LibraryLink.format(date(last)))]
        arguments["include"] = include.map { .array($0) }
        return try #require(try await ask(tools, "timeline", arguments)["items"]?.array)
    }

    private func store(_ kind: String, from first: TimeInterval, to last: TimeInterval?, value: String = "{}", in library: Library, device: Int64) async throws {
        try await library.insert(SpanRecord(
            kind: kind, deviceID: device, startDate: date(first), endDate: last.map(date), resolution: 0, identifier: nil, value: value, source: "test"
        ))
    }

    /// A sound from the start to `end`, transcribed up to `reached`.
    @discardableResult
    private func recordSound(
        _ track: SoundTrack, to end: TimeInterval, transcribedTo reached: TimeInterval, saying words: [HeardSpeech] = [], in library: Library, device: Int64
    ) async throws -> SoundRecord {
        let begun = try await library.beginSound(track, at: start)
        try await library.endSound(id: begun.id, at: date(end), byteCount: 1)
        try await library.prepareSpeech(for: testSpeechProvenance)
        let sound = try #require(try await library.soundAwaitingText(id: begun.id))
        if reached > 0 {
            let window = 0..<Int(reached * Double(SoundTrack.sampleRate))
            #expect(try await library.setSpeech(words, in: window, of: sound, deviceID: device, provenance: testSpeechProvenance, source: "test"))
        }
        if reached == end { try await library.setTextState(.read, forSound: sound, provenance: testSpeechProvenance) }
        return sound
    }

    private func sounds(_ items: [JSONValue]?) -> [[JSONValue?]] {
        (items ?? []).filter { $0["kind"] == "sound" }.map { [$0["track"], $0["start"], $0["end"], $0["transcribed"]] }
    }

    private func sound(_ track: SoundTrack, _ first: TimeInterval, _ last: TimeInterval, isTranscribed: Bool) -> [JSONValue?] {
        [.string(track.kind), .string(AgentTools.format(date(first))), .string(AgentTools.format(date(last))), .bool(isTranscribed)]
    }

    // MARK: Pictures

    /// Nothing can read a movie that is still written, and a movie can stay so for minutes.
    @Test(.timeLimit(.minutes(1)), arguments: ["moment", "moment_image", "search"])
    func thePictureOfAMomentJustPastIsGiven(tool: String) async throws {
        let (library, device) = try await makeLibrary()
        let window = WindowValue(bundleID: "com.example.Editor", applicationName: "Editor", title: "Plan", displayID: 1, isFront: true)
        let span = try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: start, endDate: nil, resolution: 0, identifier: nil,
            value: StateReading.encoded(window), source: "test"
        ))
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: TestClock()) { _ in
            FrontWindow(spanID: span, frame: nil)
        }
        let image = TestImages.pixelBuffer(lines: ["Harbor"], width: 640, height: 360)
        pipeline.submit(CaptureSample(pixelBuffer: image, displayID: 1, date: date(1)))
        let asked = tools(library, finishPictures: { await pipeline.seal(through: $0) })

        // A question about an earlier time leaves the movie as it is.
        let earlier = LibraryLink.format(date(-60))
        _ = await asked.call(tool, arguments: tool == "search" ? ["query": "Plan", "to": .string(earlier)] : ["link": .string(earlier)])
        #expect(try await library.frame(at: date(1)) == nil)

        switch tool {
        case "moment":
            #expect(try await moment(asked, at: 5)["screens"]?.array?.first?["time"]?.string == AgentTools.format(date(1)))
        case "moment_image":
            let answer = await asked.call(tool, arguments: ["link": .string(LibraryLink.format(date(5)))])
            #expect(answer["content"]?.array?.first?["type"] == "image")
        default:
            let found = try await ask(asked, tool, ["query": "Plan"])["results"]?.array
            #expect(found?.first?["time"]?.string == AgentTools.format(date(1)))
        }
        await indexer.drain()
    }

    // MARK: Periods

    @Test(.timeLimit(.minutes(1))) func aPeriodSaysWhenTheMacWasLockedOrAsleep() async throws {
        let (library, device) = try await makeLibrary()
        let kinds = [SessionStateSource.screenLockedKind, SessionStateSource.displaysAsleepKind, SessionStateSource.asleepKind]
        for (index, kind) in (kinds + [CameraStateSource.kind]).enumerated() {
            try await store(kind, from: Double(index * 10), to: 60, in: library, device: device)
        }
        let agent = tools(library)
        for include in [nil, ["notRecorded"]] as [[JSONValue]?] {
            #expect(try await timeline(agent, from: 0, to: 100, include).map { $0["kind"]?.string } == kinds)
        }
        #expect(try await timeline(agent, from: 0, to: 100, ["states"]).count == 4)
        #expect(try await timeline(agent, from: 0, to: 100, ["windows"]).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aPeriodGivesTheWordsSaid() async throws {
        let (library, device) = try await makeLibrary()
        let words = [HeardSpeech(startDate: date(10), endDate: date(12), text: "The harbor opens at nine.")]
        try await recordSound(.microphone, to: 60, transcribedTo: 60, saying: words, in: library, device: device)
        let items = try await timeline(tools(library), from: 0, to: 100, ["speech"])
        let said = items.filter { $0["kind"] != "sound" }
        #expect(said.map { $0["text"]?.string } == ["The harbor opens at nine."])
        #expect(said.first?["value"]?["reading"] == nil)
        #expect(sounds(items) == [sound(.microphone, 0, 60, isTranscribed: true)])
    }

    // MARK: Sound

    /// No words can mean that nothing was said, or that nobody has listened yet.
    @Test(.timeLimit(.minutes(1))) func soundThatWaitsIsToldApartFromSilence() async throws {
        let (library, device) = try await makeLibrary()
        let app = SoundTrack.application(Self.player)
        try await recordSound(.microphone, to: 300, transcribedTo: 300, in: library, device: device)
        try await recordSound(app, to: 300, transcribedTo: 100, in: library, device: device)
        let agent = tools(library)
        let silent = sound(.microphone, 0, 300, isTranscribed: true)
        for (seconds, expected) in [
            (20.0, [silent, sound(app, 0, 100, isTranscribed: true)]),
            (110, [silent, sound(app, 0, 100, isTranscribed: true), sound(app, 100, 300, isTranscribed: false)]),
            (200, [silent, sound(app, 100, 300, isTranscribed: false)]),
            (400, []),
        ] {
            let moment = try await moment(agent, at: seconds)
            #expect(moment["speech"] == [])
            #expect(sounds(moment["sounds"]?.array) == expected, "\(seconds)")
        }
        let items = try await timeline(agent, from: 0, to: 400, ["speech"])
        let told = sounds(items), all = [silent, sound(app, 0, 100, isTranscribed: true), sound(app, 100, 300, isTranscribed: false)]
        #expect(told.count == all.count && all.allSatisfy(told.contains), "\(told)")
        #expect(items.last?["bundleID"]?.string == Self.player)
        #expect(items.last?["reason"] == "Not transcribed yet.")
        #expect(try await timeline(agent, from: 0, to: 400).isEmpty)
    }

    /// Nothing else is recorded for hours, and the sound that waits is told of once.
    @Test(.timeLimit(.minutes(1))) func soundThatWaitsIsFoundWhereNothingElseIs() async throws {
        let (library, device) = try await makeLibrary()
        let sound = try await library.beginSound(.microphone, at: date(9 * 3_600))
        try await library.endSound(id: sound.id, at: date(9 * 3_600 + 60), byteCount: 1)
        let begun = try await library.beginSound(.microphone, at: date(30 * 3_600))
        for hours in [0.0, 20, 29] { try await store(CameraStateSource.kind, from: hours * 3_600, to: hours * 3_600 + 5, in: library, device: device) }
        let items = try await timeline(tools(library), from: 0, to: 31 * 3_600, ["speech"])
        #expect(items.map { $0["start"]?.string } == [9.0, 30].map { AgentTools.format(date($0 * 3_600)) })
        // One still being recorded has no end.
        #expect(items.last?["end"] == .null)
        #expect(begun.id != sound.id)
    }

    /// A sound says when an excluded app was at work as much as its words do.
    @Test(.timeLimit(.minutes(1))) func soundOfAnExcludedAppIsNotToldOf() async throws {
        let (library, device) = try await makeLibrary()
        for track in [SoundTrack.microphone, .application(Self.vault), .application(Self.player)] {
            try await recordSound(track, to: 300, transcribedTo: 0, in: library, device: device)
        }
        try await store(AudioStateSource.inputUseKind, from: 100, to: 200, value: #"{"bundleID":"com.example.VAULT"}"#, in: library, device: device)
        let app = sound(.application(Self.player), 0, 300, isTranscribed: false)
        let before = sound(.microphone, 0, 100, isTranscribed: false), after = sound(.microphone, 200, 300, isTranscribed: false)

        let closed = tools(library, excluding: [Self.vault])
        #expect(sounds(try await moment(closed, at: 50)["sounds"]?.array) == [before, app])
        #expect(sounds(try await moment(closed, at: 150)["sounds"]?.array) == [app])
        #expect(sounds(try await moment(closed, at: 250)["sounds"]?.array) == [app, after])
        let told = sounds(try await timeline(closed, from: 0, to: 400, ["speech"]))
        #expect(told.count == 3 && [before, app, after].allSatisfy(told.contains), "\(told)")
        #expect(sounds(try await moment(tools(library), at: 150)["sounds"]?.array).count == 3)
    }

    /// Typing is one event at the time it began; it is of a period it went on into, and of no later one.
    @Test(.timeLimit(.minutes(1))) func typingThatWentOnIntoAPeriodIsOfThePeriod() async throws {
        let (library, device) = try await makeLibrary()
        for (seconds, text) in [(0.0, "long"), (5, "short"), (25, "inside")] {
            try await library.insert(EventRecord(
                kind: InputEventRecorder.typedTextKind, deviceID: device, date: date(seconds), identifier: nil,
                value: #"{"text":"\#(text)","duration":\#(text == "long" ? 30 : 2)}"#, source: "test"
            ))
        }
        let typed = try await timeline(tools(library), from: 20, to: 40, ["events"]).map { $0["value"]?["text"]?.string }
        #expect(typed == ["long", "inside"])
        #expect(try await timeline(tools(library), from: 31, to: 40, ["events"]).isEmpty)
        let moment = try await ask(tools(library), "moment", ["link": .string(LibraryLink.format(date(30))), "around": 10])
        #expect(moment["events"]?.array?.map { $0["value"]?["text"]?.string } == ["long", "inside"])
    }

    @Test func anExcerptHoldsTheWordLookedFor() throws {
        let text = String(repeating: "filler ", count: 100) + "the lapwing nests here " + String(repeating: "after ", count: 100)
        let excerpt = try #require(AgentTools.excerpt(text, holding: ["lapwing"]).string)
        #expect(excerpt.contains("the lapwing nests here") && excerpt.hasPrefix("…filler ") && excerpt.hasSuffix("…"))
        #expect(excerpt.count <= AgentTools.excerptLength + 2)
        // A word near the start, one that is not there and a short text leave the start as it is.
        #expect(try #require(AgentTools.excerpt(text, holding: ["filler"]).string).hasPrefix("filler "))
        #expect(try #require(AgentTools.excerpt(text, holding: ["plover"]).string).hasPrefix("filler "))
        #expect(AgentTools.excerpt("a lapwing", holding: ["lapwing"]) == "a lapwing")
    }

    /// Nothing of a long text is lost between one answer and the next, also when an answer ends with a passage.
    @Test(.timeLimit(.minutes(1))) func aLongTextIsReadOnWhereItWasCut() async throws {
        let (library, device) = try await makeLibrary()
        let lines = (0..<2_500).map { String(format: "line %04d", $0) }
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(0), endDate: nil, resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "editor", elementCount: 1)), source: "test"
        ), text: TextReading(windowLines: lines))
        var seen = "", next: Double? = 0
        while let from = next {
            let moment = try await ask(tools(library), "moment", ["link": .string(LibraryLink.format(date(5))), "textFrom": .number(from)])
            let text = try #require(moment["windowText"])
            seen += (text["passages"]?.array ?? []).compactMap { $0["text"]?.string }.joined().replacing("…", with: "")
            next = text["cut"] == nil ? nil : from + Double(AgentTools.textBudget)
        }
        #expect(lines.allSatisfy { seen.contains($0) })
    }

    // MARK: Length

    private func length(_ answer: JSONValue) -> Int { answer.encoded().count }

    /// A long text, much typing and many windows at once: the answer stays under its limit, the
    /// short text is whole, and what was cut is read on without loss.
    @Test(.timeLimit(.minutes(2)), arguments: ["line", "行目"]) func aFullMomentStaysUnderTheLimit(_ word: String) async throws {
        let (library, device) = try await makeLibrary()
        let long = (0..<2_500).map { String(format: "\(word) %04d", $0) }
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(0), endDate: nil, resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "editor", elementCount: 1)), source: "test"
        ), text: TextReading(windowLines: long))
        try await library.insert(ChunkRecord(id: 1, relativePath: "missing.mov", displayID: 1, width: 1000, height: 1000, startDate: start))
        for second in 0..<60 {
            try await library.insert(frontWindow(
                id: Int64(second + 101), bundleID: "editor", appName: "Editor", windowTitle: String(repeating: "title \(second) ", count: 20), url: nil,
                displayID: 1, startDate: date(Double(second)), endDate: date(Double(second + 1))
            ))
            for part in 0..<4 {
                try await library.insert(EventRecord(
                    kind: "copied", deviceID: device, date: date(Double(second) + Double(part) / 4), identifier: nil,
                    value: "{\"text\":\"\(second).\(part) \(String(repeating: "x", count: 100))\"}", source: "test"
                ))
            }
        }
        try await library.insert(FrameRecord(id: 1, date: date(30), chunkID: 1, chunkIndex: 0, windowSpanID: 131))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "plover")]), forFrame: 1)
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        var seen = "", from: Double? = 0, count = 0
        while let next = from {
            let moment = try await ask(tools(library), "moment", ["link": .string(LibraryLink.format(date(30))), "textFrom": .number(next)])
            #expect(length(moment) <= AgentTools.answerLimit)
            #expect(moment["around"]?["truncated"] != nil && moment["eventsCut"] != nil)
            let events = try #require(moment["events"]?.array)
            // Those nearest to the moment, in their order.
            #expect(events.contains { $0["time"]?.string == AgentTools.format(date(30)) } && events.count > 20)
            let text = try #require(moment["windowText"])
            seen += (text["passages"]?.array ?? []).compactMap { $0["text"]?.string }.joined().replacing("…", with: "")
            from = try text["cut"]?.string.map { cut in
                let next = try #require(cut.firstMatch(of: #/textFrom (\d+)/#)).1
                return try #require(Double(next))
            }
            #expect(moment["screens"]?.array?.count == 1)
            count += 1
            try #require(count < 20)
        }
        #expect(count > 1 && long.allSatisfy { seen.contains($0) })
    }

    /// A period of more than an answer holds is told of in parts, each of which says where the next begins.
    @Test(.timeLimit(.minutes(1))) func aLongPeriodIsReadOnWithoutLoss() async throws {
        let (library, device) = try await makeLibrary()
        for index in 0..<200 {
            try await library.insert(EventRecord(
                kind: "copied", deviceID: device, date: date(Double(index)), identifier: nil,
                value: "{\"text\":\"\(index) \(String(repeating: "x", count: 500))\"}", source: "test"
            ))
        }
        var seen: Set<String> = [], from: String? = LibraryLink.format(date(0)), count = 0
        while let next = from {
            let part = try await ask(tools(library), "timeline", ["from": .string(next), "to": .string(LibraryLink.format(date(300))), "include": ["events"]])
            #expect(length(part) <= AgentTools.answerLimit)
            seen.formUnion((part["items"]?.array ?? []).compactMap { $0["time"]?.string })
            let truncated = part["truncated"]?.string
            // A higher limit would give no more.
            #expect(truncated?.contains("limit") != true)
            from = try truncated.map { String(try #require($0.firstMatch(of: #/next at ([^ ]+):/#)).1) }
            count += 1
            try #require(count < 20)
        }
        #expect(count > 2 && seen.count == 200)
    }

    // MARK: Times

    /// A call near a moment is told of with what held then, and is told apart from it.
    @Test(.timeLimit(.minutes(1))) func aCallThatWasOverIsNotToldAsHeld() async throws {
        let (library, device) = try await makeLibrary()
        let call = StateReading.encoded(InteractionValue(type: "INStartCallIntent", bundleID: "com.example.phone", direction: "received", entities: []))
        try await store(SpanRecord.interactionKind, from: 0, to: 20, value: call, in: library, device: device)
        try await store(CameraStateSource.kind, from: 0, to: 60, in: library, device: device)
        let agent = tools(library)
        for (seconds, held) in [(10.0, nil), (30, false)] as [(TimeInterval, JSONValue?)] {
            let states = try #require(try await moment(agent, at: seconds)["states"]?.array)
            #expect(states.count == 2)
            #expect(states.first { $0["kind"]?.string == SpanRecord.interactionKind }?["held"] == held)
            #expect(states.first { $0["kind"]?.string == CameraStateSource.kind }?["held"] == nil)
        }
    }

    /// What played or was in use near a moment is told of with its own times, and is told apart
    /// from what held then. What is near is not what is far.
    @Test(.timeLimit(.minutes(1))) func aStateThatEndedJustBeforeIsToldAsNotHeld() async throws {
        let (library, device) = try await makeLibrary()
        try await store(CameraStateSource.kind, from: 0, to: 20, in: library, device: device)
        try await store(AudioStateSource.inputUseKind, from: 45, to: 100, in: library, device: device)
        try await store(InputIdleSource.kind, from: 200, to: 300, in: library, device: device)
        let agent = tools(library)
        let answer = try await moment(agent, at: 30)
        let states = try #require(answer["states"]?.array)
        #expect(states.map { $0["kind"]?.string } == [CameraStateSource.kind, AudioStateSource.inputUseKind])
        #expect(states.allSatisfy { $0["held"] == false } && answer["statesCut"] == nil)
        // At a moment inside it, it is told as held.
        let held = try #require(try await moment(agent, at: 10)["states"]?.array)
        #expect(held.first { $0["kind"]?.string == CameraStateSource.kind }.map { $0["held"] == nil } == true)
        // Many at once: those nearest are given, and that there are more is said.
        for index in 0..<60 {
            try await store(InputIdleSource.kind, from: 400 + Double(index) / 4, to: 400.1 + Double(index) / 4, in: library, device: device)
        }
        let full = try await moment(agent, at: 420)
        let near = try #require(full["states"]?.array)
        #expect(near.count < 60 && near.last?["start"]?.string == AgentTools.format(date(414.75)) && full["statesCut"] != nil)
    }

    /// A period with more items than asked for says where it goes on. Asked again from there it
    /// leaves nothing out, also where several items are of one time or of one written time.
    @Test(.timeLimit(.minutes(1))) func aPeriodCutAtItsLimitIsReadOnWithoutALoss() async throws {
        let (library, device) = try await makeLibrary()
        let times = [1.0, 2, 3, 4, 4, 4, 5.000_4, 5.000_6, 6, 7, 8, 9]
        for (index, seconds) in times.enumerated() {
            try await library.insert(EventRecord(
                kind: "click", deviceID: device, date: date(seconds), identifier: nil, value: #"{"number":\#(index)}"#, source: "test"
            ))
        }
        let asked = tools(library)
        var from = LibraryLink.format(date(0)), found: Set<Double> = [], asks = 0
        while true {
            let answer = try await ask(asked, "timeline", ["from": .string(from), "to": .string(LibraryLink.format(date(10))), "include": ["events"], "limit": 5])
            found.formUnion(try #require(answer["items"]?.array).compactMap { $0["value"]?["number"]?.number })
            asks += 1
            guard let truncated = answer["truncated"]?.string, asks < 10 else { break }
            let next = try #require(truncated.firstMatch(of: #/the next at (\S+): /#)).output.1
            #expect(String(next) != from)
            from = String(next)
        }
        #expect(found.count == times.count && asks < 10)
    }

    /// Between two pages the app's text can be held for neither. That is said, and the text
    /// of the page before is not given for the new one.
    @Test(.timeLimit(.minutes(1))) func aWindowWhoseTextWasNotReadSaysSo() async throws {
        let (library, device) = try await makeLibrary()
        for (id, seconds) in [(1, 0.0), (2, 10)] as [(Int64, TimeInterval)] {
            try await library.insert(frontWindow(
                id: id, bundleID: "browser", appName: "Browser", windowTitle: "Page \(id)", url: nil, displayID: 1,
                startDate: date(seconds), endDate: date(seconds + 10)
            ))
        }
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(0), endDate: date(10), resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "browser", elementCount: 1)), source: "test"
        ), text: TextReading(windowLines: ["osprey"]))
        let agent = tools(library)
        let first = try await moment(agent, at: 5), second = try await moment(agent, at: 12)
        #expect(first["windowText"] != nil && first["windowTextNote"] == nil)
        #expect(second["windowText"] == nil && second["windowTextNote"] == .string(AgentTools.noWindowText))
        // Where nothing was in front there is no window to speak of.
        #expect(try await moment(agent, at: 40)["windowTextNote"] == nil)
    }

    /// Times are written to the millisecond. Each leads back to the picture or the event it is of,
    /// also to a picture taken while no window in front was known, which is shown at its own instant only.
    @Test(.timeLimit(.minutes(1)), arguments: [100.000_4, 100.000_6, 100.0, 5.000_4, 9.999_9])
    func aTimeAsWrittenLeadsToWhatItIsTheTimeOf(seconds: TimeInterval) async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil, displayID: 1, startDate: start, endDate: date(9.999_9)
        ))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 640, height: 360, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: date(seconds), chunkID: 1, chunkIndex: 0, windowSpanID: seconds < 10 ? 1 : nil))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        try await library.insert(EventRecord(kind: "click", deviceID: device, date: date(seconds), identifier: nil, value: "{}", source: "test"))
        let asked = tools(library)
        let items = try await timeline(asked, from: 0, to: 200, ["pictures", "events"])
        let picture = try #require(items.first { $0["kind"] == "picture" }), event = try #require(items.first { $0["kind"] == "click" })
        #expect(picture["time"] == event["time"])
        for way in ["time", "moment"] {
            let moment = try await ask(asked, "moment", ["link": try #require(picture[way])])
            #expect(moment["screens"]?.array?.map { $0["time"] } == [picture["time"]], "\(way)")
            #expect(moment["time"] == picture["time"])
        }
        let from = try await ask(asked, "timeline", ["from": try #require(event["time"]), "to": .string(LibraryLink.format(date(200))), "include": ["events"]])
        #expect(from["items"]?.array?.count == 1 && from["from"] == event["time"])
    }

    /// A picture that is not given does not take the place of one that is, taken in the same millisecond.
    @Test(.timeLimit(.minutes(1))) func aHiddenPictureDoesNotMoveATimeAsWritten() async throws {
        let (library, _) = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "editor", appName: "Editor", windowTitle: "Osprey", url: nil, displayID: 1, startDate: start, endDate: date(50.000_3)
        ))
        try await library.insert(frontWindow(
            id: 2, bundleID: Self.vault, appName: "Vault", windowTitle: "Codes", url: nil, displayID: 1, startDate: date(50.000_3), endDate: date(60)
        ))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 640, height: 360, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: date(50.000_2), chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(50.000_6), chunkID: 1, chunkIndex: 1, windowSpanID: 2))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        let link: [String: JSONValue] = ["link": .string(LibraryLink.moment(of: date(50.000_2)).url(scheme: "test-links").absoluteString)]
        let open = try await ask(tools(library), "moment", link)
        #expect(open["screens"]?.array?.map { $0["app"] } == ["Vault"])
        let restricted = try await ask(tools(library, excluding: [Self.vault]), "moment", link)
        #expect(restricted["screens"]?.array?.map { $0["app"] } == ["Editor"])
    }
}
