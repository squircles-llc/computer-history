import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import App

/// Links that name what the library holds, and the search's period.
@Suite(.temporaryFolder)
struct AgentAccessTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// A library with one sealed chunk, ready for frames.
    private func makeLibrary() async throws -> (library: Library, location: LibraryLocation) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentAccessTests-\(UUID().uuidString)"))
        let library = try Library(location: location)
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
            id: id, bundleID: app, appName: app.capitalized, windowTitle: title, url: url, displayID: 1, startDate: date, endDate: date
        ))
        try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: id)
        return date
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
        #expect(LibraryLink.date(from: "2026-12-10T14:03:22.512+01:00") == Date(timeIntervalSince1970: 1_796_907_802.512))
        #expect(LibraryLink.date(from: "2026-12-10T13:03:22Z") == Date(timeIntervalSince1970: 1_796_907_802))
        let day = try #require(LibraryLink.date(from: "2026-12-10", timeZone: TimeZone(identifier: "America/Los_Angeles")!))
        #expect(day == Date(timeIntervalSince1970: 1_796_860_800 + 8 * 3600))
    }

    /// Spans stored before spans had UUIDs get one each when the library is opened, and a
    /// span's UUID finds it.
    @Test(.timeLimit(.minutes(1))) func spansStoredBeforeGetUUIDsOfTheirOwn() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "AgentAccessTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, from: 0, to: 24, device: .current)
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
    }

    // MARK: Search by period

    @Test(.timeLimit(.minutes(1))) func aPeriodKeepsSearchResultsWithinIt() async throws {
        let (library, _) = try await makeLibrary()
        try await record(1, in: library, minutes: 0, app: "a", title: "One", text: "budget for the spring")
        try await record(2, in: library, minutes: 60, app: "b", title: "Two", text: "budget review notes")
        try await record(3, in: library, minutes: 120, app: "c", title: "Three", text: "unrelated")

        let all = try await library.search(SearchQuery(text: "budget"))
        #expect(Set(all.map(\.id)) == [1, 2])
        let early = DateInterval(start: start.addingTimeInterval(-60), end: start.addingTimeInterval(30 * 60))
        let found = try await library.search(SearchQuery(text: "budget", period: early))
        #expect(found.map(\.id) == [1])
        // The passage that led to a result is named.
        let passageID = try #require(found.first?.passageID)
        #expect(try await library.passages(identifiers: [passageID]).first?.text == "budget for the spring")
        // A period alone gives the windows in front within it.
        let late = DateInterval(start: start.addingTimeInterval(50 * 60), end: start.addingTimeInterval(130 * 60))
        #expect(try await library.search(SearchQuery(period: late)).map(\.id) == [3, 2])
    }

}
