import Foundation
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

    private func moment(_ fixture: Fixture, at seconds: TimeInterval, excluding excluded: Set<String> = []) async throws -> JSONValue {
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        let library = fixture.library
        let tools = AgentTools(
            library: library, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links"
        )
        let result = await tools.call("moment", arguments: ["link": .string(LibraryLink.format(date(seconds)))])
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
}
