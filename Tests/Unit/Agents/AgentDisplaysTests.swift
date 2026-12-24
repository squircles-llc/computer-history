import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import App

/// What an agent is told of a moment when the Mac had more than one display.
@Suite(.temporaryFolder)
struct AgentDisplaysTests {
    private static let vault = "com.example.Vault"
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private struct Fixture {
        let library: Library
        let device: Int64
    }

    /// An editor in front on the first display and a chat on the second, whose picture is
    /// older because nothing on it changed since.
    private func makeFixture(chat: String = "com.example.Chat", secondNumber: UInt32? = 2) async throws -> Fixture {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentDisplaysTests-\(UUID().uuidString)"))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        let fixture = Fixture(library: library, device: try await library.deviceID(identifier: "test-device", model: "Test"))
        for display in [
            DisplayValue(displayID: 1, height: 900, isMain: true, name: "Built-in Display", scale: 2, width: 1440, x: 0, y: 0),
            DisplayValue(displayID: secondNumber, height: 1080, isMain: false, name: "Studio", scale: 1, width: 1920, x: 1440, y: 0),
        ] {
            try await store(SystemStateSource.displayKind, StateReading.encoded(display), identifier: display.name, in: fixture)
        }
        let editor = try await store(SpanRecord.windowKind, StateReading.encoded(WindowValue(
            bundleID: "com.example.Editor", applicationName: "Editor", title: "Plan", displayID: 1, frame: [0, 30, 1440, 870], isFront: true
        )), in: fixture)
        let other = try await store(SpanRecord.windowKind, StateReading.encoded(WindowValue(
            bundleID: chat, applicationName: "Chat", title: "Team", displayID: 2, frame: [1500, 100, 800, 600], isFront: false
        )), in: fixture)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 2, width: 1920, height: 1080, startDate: date(1)))
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 2880, height: 1800, startDate: date(2)))
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 0, windowSpanID: other))
        try await library.insert(FrameRecord(id: 2, date: date(2), chunkID: 2, chunkIndex: 0, windowSpanID: editor))
        try await library.insert(FrameRecord(id: 3, date: date(300), chunkID: 2, chunkIndex: 1, windowSpanID: editor))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        return fixture
    }

    @discardableResult
    private func store(_ kind: String, _ value: String, identifier: String? = nil, from first: TimeInterval = 0, to last: TimeInterval? = nil, in fixture: Fixture) async throws -> Int64 {
        try await fixture.library.insert(SpanRecord(
            kind: kind, deviceID: fixture.device, startDate: date(first), endDate: last.map(date), resolution: 0, identifier: identifier,
            value: value, source: "test"
        ))
    }

    private func tools(_ library: Library, excluding excluded: Set<String> = []) -> AgentTools {
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        return AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links"
        )
    }

    private func moment(_ fixture: Fixture, at seconds: TimeInterval, excluding excluded: Set<String> = []) async throws -> JSONValue {
        let result = await tools(fixture.library, excluding: excluded).call("moment", arguments: ["link": .string(LibraryLink.format(date(seconds)))])
        #expect(try AnswerForm.faults(of: result) == [])
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func screens(_ moment: JSONValue) -> [[String?]] {
        (moment["screens"]?.array ?? []).map { [$0["display"]?.string, $0["app"]?.string, $0["window"]?.string, $0["time"]?.string] }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [2, nil] as [UInt32?])
    func everyDisplayIsGivenWithItsOwnWindowAndTime(secondNumber: UInt32?) async throws {
        let moment = try await moment(makeFixture(secondNumber: secondNumber), at: 310)
        #expect(screens(moment) == [
            ["Built-in Display", "Editor", "Plan", AgentTools.format(date(300))],
            ["Studio", "Chat", "Team", AgentTools.format(date(1))],
        ])
        let windows = try #require(moment["windows"]?.array)
        let chat = try #require(windows.first { $0["app"] == "Chat" })
        #expect(chat["display"] == "Studio")
        #expect(chat["frame"] == [1500, 100, 800, 600])
    }

    /// The picture of a display from before a stretch without recording says nothing of after.
    @Test(.timeLimit(.minutes(1))) func aDisplayIsLeftOutWhenRecordingStoppedSinceItsPicture() async throws {
        let fixture = try await makeFixture()
        try await store(SessionStateSource.asleepKind, "{}", from: 100, to: 200, in: fixture)
        #expect(screens(try await moment(fixture, at: 310)).map { $0[1] } == ["Editor"])
    }

    @Test(.timeLimit(.minutes(1))) func anExcludedAppOnTheOtherDisplayIsNotShown() async throws {
        let fixture = try await makeFixture(chat: Self.vault)
        let moment = try await moment(fixture, at: 310, excluding: [Self.vault])
        #expect(!screens(moment).contains { $0[1] == "Chat" })
        #expect(moment["windows"]?.array?.contains { $0["app"] == "Chat" } == false)
    }

    private func pictures(_ fixture: Fixture, excluding excluded: Set<String> = [], limit: Int = 500) async throws -> [[String?]] {
        let result = await tools(fixture.library, excluding: excluded).call("timeline", arguments: [
            "from": .string(AgentTools.format(date(0))), "to": .string(AgentTools.format(date(40_000))), "include": ["pictures"], "limit": .number(Double(limit)),
        ])
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        let items = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))["items"]?.array ?? []
        return items.map { [$0["kind"]?.string, $0["display"]?.string, $0["app"]?.string, $0["time"]?.string] }
    }

    /// A period tells when each picture was taken, also one hours after anything else happened.
    @Test(.timeLimit(.minutes(1))) func aPeriodTellsWhenPicturesWereTaken() async throws {
        let fixture = try await makeFixture()
        try await fixture.library.insert(ChunkRecord(id: 3, relativePath: "3.mov", displayID: 1, width: 2880, height: 1800, startDate: date(36_000)))
        try await fixture.library.insert(FrameRecord(id: 4, date: date(36_000), chunkID: 3, chunkIndex: 0, windowSpanID: nil))
        try await fixture.library.sealChunk(id: 3, frameCount: 1, byteCount: 1)
        let all: [[String?]] = [
            ["picture", "Studio", "Chat", AgentTools.format(date(1))], ["picture", "Built-in Display", "Editor", AgentTools.format(date(2))],
            ["picture", "Built-in Display", "Editor", AgentTools.format(date(300))], ["picture", "Built-in Display", nil, AgentTools.format(date(36_000))],
        ]
        #expect(try await pictures(fixture) == all)
        #expect(try await pictures(fixture, limit: 2) == Array(all.prefix(2)))
    }

    /// One call gives what came before and after a moment too, as far as asked.
    @Test(.timeLimit(.minutes(1))) func aMomentGivesWhatIsAroundIt() async throws {
        let fixture = try await makeFixture()
        for (seconds, expected) in [(nil, [300.0]), (299, [1, 2, 300])] as [(Double?, [Double])] {
            var arguments: [String: JSONValue] = ["link": .string(LibraryLink.format(date(300)))]
            arguments["around"] = seconds.map { .number($0) }
            let result = await tools(fixture.library).call("moment", arguments: arguments)
            let text = try #require(result["content"]?.array?.first?["text"]?.string)
            let around = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))["around"]
            #expect(around?["from"]?.string == AgentTools.format(date(300 - (seconds ?? 30))))
            let items = around?["items"]?.array ?? []
            #expect(items.filter { $0["kind"] == "picture" }.map { $0["time"]?.string } == expected.map { AgentTools.format(date($0)) })
            #expect(items.contains { $0["kind"] == "window" && $0["app"] == "Editor" })
        }
    }

    /// The chat is on screen all along, so none of the pictures may be told of.
    @Test(.timeLimit(.minutes(1))) func aPeriodTellsOfNoPictureWithAnExcludedApp() async throws {
        #expect(try await pictures(makeFixture(chat: Self.vault), excluding: [Self.vault]).isEmpty)
    }

    /// A window's own frame is the area to ask for, and it comes with every pixel recorded.
    @Test(.timeLimit(.minutes(1))) func anAreaOfADisplayIsGivenWithEveryPixel() async throws {
        let fixture = try await makeFixture()
        let library = fixture.library
        let url = library.location.chunkURL(relativePath: "2.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try await ChunkWriter(url: url, width: 2880, height: 1800)
        for _ in 0..<2 { _ = try await writer.append(TestImages.pixelBuffer(lines: ["Plan"], width: 2880, height: 1800)) }
        _ = try await writer.finish()
        let tools = tools(library)
        func size(_ area: [JSONValue]) async throws -> [Int]? {
            let answer = await tools.call("moment_image", arguments: ["link": .string(LibraryLink.format(date(310))), "displayID": 1, "area": .array(area)])
            guard let data = answer["content"]?.array?.first?["data"]?.string.flatMap({ Data(base64Encoded: $0) }),
                  let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return [image.width, image.height]
        }
        #expect(try await size([100, 200, 50, 40]) == [100, 80])
        // What lies outside the display is left out, and an area of another display is refused.
        #expect(try await size([1400, 880, 100, 100]) == [80, 40])
        #expect(try await size([1500, 100, 800, 600]) == nil)
        #expect(try await size([0, 0, 10]) == nil)
    }

    /// Whatever a moment tells of a display's screen is the picture that `moment_image` gives
    /// for the same link: across breaks in the recording, a display that was taken away, a
    /// change of the window in use, pictures of no window, and the links of the pictures.
    @Test(.timeLimit(.minutes(2))) func aMomentAndItsImageAreOfTheSamePicture() async throws {
        let fixture = try await makeFixture()
        let library = fixture.library
        try await store(SessionStateSource.asleepKind, "{}", from: 100, to: 200, in: fixture)
        try await store(SpanRecord.unavailableKind, "{}", identifier: Permission.screenRecording.identifier, from: 400, to: 450, in: fixture)
        try await store(SystemStateSource.displayKind, StateReading.encoded(
            DisplayValue(displayID: 3, height: 900, isMain: false, name: "Projector", scale: 1, width: 1440, x: -1440, y: 0)
        ), identifier: "Projector", from: 0, to: 460, in: fixture)
        try await store(SpanRecord.windowKind, StateReading.encoded(WindowValue(
            bundleID: "com.example.Chat", applicationName: "Chat", title: "Team", displayID: 2, frame: [1500, 100, 800, 600], isFront: true
        )), from: 500, to: 600, in: fixture)
        for (id, display, seconds) in [(3, 3, 455), (4, 2, 520), (5, 1, 650)] as [(Int64, UInt32, Double)] {
            try await library.insert(ChunkRecord(id: id, relativePath: "\(id).mov", displayID: display, width: 200, height: 100, startDate: date(seconds)))
            try await library.insert(FrameRecord(id: id + 1, date: date(seconds), chunkID: id, chunkIndex: 0, windowSpanID: nil))
            try await library.sealChunk(id: id, frameCount: 1, byteCount: 1)
        }
        for (id, count) in [(1, 1), (2, 2), (3, 1), (4, 1), (5, 1)] {
            let url = library.location.chunkURL(relativePath: "\(id).mov")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let writer = try await ChunkWriter(url: url, width: 200, height: 100)
            for _ in 0..<count { _ = try await writer.append(TestImages.pixelBuffer(lines: ["\(id)"], width: 200, height: 100)) }
            _ = try await writer.finish()
        }
        let tools = tools(library)
        func caption(_ answer: [String: JSONValue]) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self, from: Data((answer["content"]?.array?.last?["text"]?.string ?? "").utf8))
        }
        var given = 0, refused = 0
        for seconds in [0, 1, 2, 50, 99, 100, 150, 200, 201, 299, 300, 310, 399, 400, 425, 450, 454, 455, 459, 460, 461, 499, 500, 519, 520, 599, 600, 649, 650, 651, 5_000] as [Double] {
            let link = JSONValue.string(LibraryLink.format(date(seconds)))
            let moment = try await moment(fixture, at: seconds)
            let screens = try #require(moment["screens"]?.array)
            for display in [nil, 1, 2, 3] as [Double?] {
                let place = Comment(rawValue: "at \(seconds), display \(display ?? 0)")
                var arguments: [String: JSONValue] = ["link": link]
                if let display { arguments["displayID"] = .number(display) }
                let image = await tools.call("moment_image", arguments: arguments)
                guard let told = screens.first(where: { display == nil || $0["displayID"]?.number == display }) else {
                    #expect(image["isError"] == true, place)
                    #expect(image["content"]?.array?.first?["text"] == "No picture of the screen is held for this moment.", place)
                    refused += 1
                    continue
                }
                try #require(image["isError"] == false, place)
                let shown = try caption(image)
                #expect(shown["time"] == told["time"] && shown["moment"] == told["moment"] && shown["displayID"] == told["displayID"], place)
                given += 1
                // The picture's own link leads to that very picture.
                let own: [String: JSONValue] = ["link": try #require(told["moment"]), "displayID": try #require(told["displayID"])]
                let again = await tools.call("moment_image", arguments: own)
                try #require(again["isError"] == false, place)
                #expect(try caption(again)["time"] == told["time"], place)
            }
        }
        #expect(given > 20 && refused > 20)
    }

    /// Recordings from before each picture had the window of its own display name the window
    /// in use instead. What an excluded app hides is the same for both: every picture taken
    /// while a window of it was on either display, and no other.
    @Test(.timeLimit(.minutes(2)), arguments: 1...6 as ClosedRange<UInt64>)
    func anExcludedAppHidesTheSamePicturesOnEitherDisplay(seed: UInt64) async throws {
        struct Step { let apps: [String], active: Int }
        var state = seed
        func random(_ count: UInt64) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % count)
        }
        let apps = ["com.example.Editor", "com.example.Chat", Self.vault]
        var steps = [Step(apps: [Self.vault, apps[0]], active: 0), Step(apps: [Self.vault, apps[0]], active: 1),
                     Step(apps: [apps[0], Self.vault], active: 0), Step(apps: [apps[0], Self.vault], active: 1), Step(apps: [apps[0], apps[1]], active: 0)]
        steps += (0..<25).map { _ in Step(apps: [apps[random(3)], apps[random(3)]], active: random(2)) }

        func library(ownWindow: Bool) async throws -> Fixture {
            let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentDisplaysTests-\(UUID().uuidString)"))
            let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
            let fixture = Fixture(library: library, device: try await library.deviceID(identifier: "test-device", model: "Test"))
            for display in [1, 2] as [Int64] {
                try await library.insert(ChunkRecord(id: display, relativePath: "\(display).mov", displayID: UInt32(display), width: 100, height: 100, startDate: start))
            }
            var frame: Int64 = 0
            for (index, step) in steps.enumerated() {
                let begun = Double(index) * 10
                var windows: [Int64] = []
                for display in [0, 1] {
                    windows.append(try await store(SpanRecord.windowKind, StateReading.encoded(WindowValue(
                        bundleID: step.apps[display], applicationName: step.apps[display], title: "Window \(index)", displayID: UInt32(display + 1),
                        frame: [0, 0, 50, 50], isFront: display == step.active
                    )), from: begun, to: begun + 10, in: fixture))
                }
                // The first pictures are of the instant at which the windows changed.
                for (offset, display) in [(0.0, 0), (0, 1), (4, 1), (6, 0)] {
                    frame += 1
                    try await library.insert(FrameRecord(
                        id: frame, date: date(begun + offset), chunkID: Int64(display + 1), chunkIndex: Int(frame), windowSpanID: windows[ownWindow ? display : step.active]
                    ))
                    try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "harbor \(frame)")]), forFrame: frame)
                }
            }
            for display in [1, 2] as [Int64] { try await library.sealChunk(id: display, frameCount: steps.count * 2, byteCount: 1) }
            return fixture
        }
        func isHidden(at seconds: Double) -> Bool { steps[min(Int(seconds / 10), steps.count - 1)].apps.contains(Self.vault) }

        let earlier = try await library(ownWindow: false), now = try await library(ownWindow: true)
        for seconds in stride(from: 0, to: Double(steps.count) * 10, by: 1) {
            let before = try await moment(earlier, at: seconds, excluding: [Self.vault]), after = try await moment(now, at: seconds, excluding: [Self.vault])
            func pictures(_ moment: JSONValue) -> [[JSONValue?]] { (moment["screens"]?.array ?? []).map { [$0["displayID"], $0["time"], $0["text"]] } }
            #expect(pictures(before) == pictures(after), "\(seconds)")
            // The links of windows are of their own library.
            func windows(_ moment: JSONValue) -> [[String: JSONValue]] { (moment["windows"]?.array ?? []).map { ($0.object ?? [:]).filter { $0.key != "link" } } }
            #expect(windows(before) == windows(after) && before["screensNote"] == after["screensNote"], "\(seconds)")
            let told = String(decoding: after.encoded(), as: UTF8.self)
            #expect(!told.localizedCaseInsensitiveContains("vault"), "\(seconds)")
            if !isHidden(at: seconds) { #expect(!pictures(after).isEmpty, "\(seconds)") }
            for picture in after["screens"]?.array ?? [] {
                let taken = try #require(picture["time"]?.string.flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) })
                #expect(!isHidden(at: taken.timeIntervalSince(start)), "\(seconds)")
            }
        }
        for fixture in [earlier, now] {
            let result = await tools(fixture.library, excluding: [Self.vault]).call("search", arguments: ["query": "harbor", "limit": 100])
            let text = try #require(result["content"]?.array?.first?["text"]?.string)
            let results = try #require(JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))["results"]?.array)
            #expect(!results.isEmpty && !text.localizedCaseInsensitiveContains("vault"))
            for found in results {
                let taken = try #require(found["time"]?.string.flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) })
                #expect(!isHidden(at: taken.timeIntervalSince(start)))
            }
        }
    }
}
