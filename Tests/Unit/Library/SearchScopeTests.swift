import CoreGraphics
import Foundation
import Testing
@testable import App

/// The same period can be searched repeatedly as more text, pictures and
/// windows arrive. Each search must see everything visible to the library.
@Suite(.temporaryFolder)
struct SearchScopeTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func makeLibrary() async throws -> Library {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SearchScopeTests-\(UUID().uuidString)"))
        let library = try Library(location: location, commitInterval: nil)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        return library
    }

    private func reading(_ text: String) -> TextReading {
        TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)])
    }

    @Test func aFrameCanGainAndLoseTextAndPicturesInsideThePeriod() async throws {
        let library = try await makeLibrary()
        let ranges = VectorRanges.exact(dimension: 2)
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: ranges)
        let period = DateInterval(start: date(1), end: date(2))
        func scope(_ words: String = "harbor", pictures: Bool = true) async throws -> SearchScope {
            try #require(try await library.scope(of: SearchQuery(text: words), periods: [period], withPictures: pictures))
        }
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        #expect(try await scope().readings.isEmpty)
        let first = try #require(try await library.setReading(reading("harbor"), forFrame: 1))
        let inside = try await scope(pictures: false)
        #expect(inside.readings.identifiers == [first])
        #expect(inside.entries.count == 1)
        #expect(inside.pictures == nil)
        // A later capture, a change of words and a request for pictures can all
        // reuse the same nonempty bitset of entries.
        try await library.insert(FrameRecord(id: 3, date: date(3), chunkID: 1, chunkIndex: 2, windowSpanID: nil))
        try await library.setReading(reading("cove"), forFrame: 3)
        let repeated = try await scope("har")
        #expect(repeated.pictures?.isEmpty == true)
        let shared = inside.entries.words.withUnsafeBufferPointer { earlier in
            repeated.entries.words.withUnsafeBufferPointer { $0.baseAddress == earlier.baseAddress }
        }
        #expect(shared)

        // A frame at the inclusive end arrives late.
        try await library.insert(FrameRecord(id: 2, date: date(2), chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        let second = try #require(try await library.setReading(reading("lighthouse"), forFrame: 2))
        #expect(try await scope("lighthouse").readings.identifiers == [first, second])
        let picture = FramePicture(hash: Data([1]), vector: ranges.coded([1, 0]), box: CGRect(x: 0, y: 0, width: 1, height: 1))
        try await library.setPictures([picture], forFrame: 1)
        #expect(try await scope().pictures?.count == 1)
        #expect(try await scope(pictures: false).pictures == nil)
        #expect(try await scope().pictures?.count == 1)
        try await library.setPictures([], forFrame: 1)
        #expect(try await scope().pictures?.isEmpty == true)
        try await library.setNoText(forFrame: 2)
        #expect(try await scope().entries.identifiers == inside.entries.identifiers)
        let replacement = try #require(try await library.setReading(reading("pier"), forFrame: 1))
        #expect(try await scope().readings.identifiers == [replacement])
    }

    @Test func aDifferentAppSiteOrPeriodGetsItsOwnMatches() async throws {
        let library = try await makeLibrary()
        for id in 1...2 {
            let time = Double(id * 10)
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: "app\(id)", appName: "App", windowTitle: "Window \(id)", url: "https://page\(id).example.org",
                displayID: 1, startDate: date(time), endDate: date(time + 5)
            ))
            try await library.insert(FrameRecord(id: Int64(id), date: date(time), chunkID: 1, chunkIndex: id - 1, windowSpanID: Int64(id)))
            try await library.setReading(reading("harbor \(id)"), forFrame: Int64(id))
        }
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        let both = DateInterval(start: date(10), end: date(20))
        let last = DateInterval(start: date(20), end: date(25))
        var query = SearchQuery(text: "harbor", bundleIDs: ["app1"], period: both)
        #expect(try await library.search(query).map(\.frame?.id) == [1])
        query.bundleIDs = ["app2"]
        #expect(try await library.search(query).map(\.frame?.id) == [2])
        query.hosts = ["page1.example.org"]
        #expect(try await library.search(query).isEmpty)
        query.bundleIDs = []
        #expect(try await library.search(query).map(\.frame?.id) == [1])
        query.period = last
        #expect(try await library.search(query).isEmpty)
        query.hosts = []
        #expect(try await library.search(query).map(\.frame?.id) == [2])
        #expect(try await library.scope(of: query, periods: [both], withPictures: false) == nil)
    }

    @Test func anOpenMovieDoesNotHideEarlierMatchesInTheSameWindow() async throws {
        let library = try await makeLibrary()
        try await library.insert(frontWindow(
            id: 1, bundleID: "browser", appName: "Browser", windowTitle: "Coast", url: "https://coast.example.org",
            displayID: 1, startDate: start, endDate: date(6)
        ))
        // The same words stay on screen through a movie boundary.
        var readingID: Int64?
        func addFrames(_ ids: ClosedRange<Int64>, to chunk: Int64) async throws {
            for (index, id) in ids.enumerated() {
                try await library.insert(FrameRecord(id: id, date: date(Double(id)), chunkID: chunk, chunkIndex: index, windowSpanID: 1))
                let stored = try #require(try await library.setReading(reading("harbor"), forFrame: id))
                if let readingID { #expect(stored == readingID) }
                readingID = stored
            }
        }
        try await addFrames(1...2, to: 1)
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(3)))
        try await addFrames(3...4, to: 2)

        let words = SearchQuery(text: "harbor")
        let window = SearchQuery(bundleIDs: ["browser"])
        let scoped = SearchQuery(
            text: "harbor", bundleIDs: ["browser"], hosts: ["coast.example.org"], period: DateInterval(start: date(2), end: date(3))
        )
        let recent = SearchQuery(text: "harbor", period: DateInterval(start: date(3), end: date(4)))
        #expect(try await library.frame(id: 4) == nil)
        #expect(try await library.search(words).map(\.frame?.id) == [2])
        #expect(try await library.search(window).map(\.frame?.id) == [2])
        #expect(try await library.search(scoped).map(\.frame?.id) == [2])
        #expect(try await library.search(recent).isEmpty)

        try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        #expect(try await library.frame(id: 4) != nil)
        #expect(try await library.search(words).map(\.frame?.id) == [4])
        #expect(try await library.search(window).map(\.frame?.id) == [4])
        #expect(try await library.search(scoped).map(\.frame?.id) == [3])
        #expect(try await library.search(recent).map(\.frame?.id) == [4])
    }

    @Test func aLimitCountsPlayableReadingsInTheirOriginalOrder() async throws {
        let library = try await makeLibrary()
        for chunk in Int64(2)...3 {
            try await library.insert(ChunkRecord(
                id: chunk, relativePath: "\(chunk).mov", displayID: UInt32(chunk), width: 10, height: 10, startDate: start
            ))
        }
        // Two visits on the first display, two unfinished pictures on the second,
        // and the newest visit already complete on the third.
        for (offset, chunk) in [Int64(1), 1, 2, 2, 3].enumerated() {
            let id = Int64(offset + 1)
            try await library.insert(FrameRecord(id: id, date: date(600 * Double(id)), chunkID: chunk, chunkIndex: offset % 2, windowSpanID: nil))
            try await library.setReading(TextReading(source: .recognition, passages: [
                .init(part: .frontWindow, text: "harbor"), .init(part: .frontWindow, text: "page \(id)"),
            ]), forFrame: id)
        }
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        try await library.sealChunk(id: 3, frameCount: 1, byteCount: 1)
        let query = SearchQuery(text: "harbor")
        #expect(try await library.search(query, limit: 2).map(\.frame?.id) == [5, 2])
        #expect(try await library.search(query, limit: 3).map(\.frame?.id) == [5, 2, 1])
        try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        #expect(try await library.search(query, limit: 2).map(\.frame?.id) == [5, 4])
    }

    @Test func theFilterUsesTheSameEqualityAsSQLite() async throws {
        let library = try await makeLibrary()
        let period = DateInterval(start: start, end: date(2))
        try await library.insert(frontWindow(
            id: 1, bundleID: "org.example.K", appName: "App", windowTitle: "harbor", url: nil, displayID: 1, startDate: start, endDate: date(2)
        ))
        var query = SearchQuery(text: "harbor", bundleIDs: ["org.example.K"])
        #expect(try await library.scope(of: query, periods: [period], withPictures: false)?.entries.count == 1)
        // The Kelvin sign compares equal to K in Swift, but binds different UTF-8 bytes.
        query.bundleIDs = ["org.example.\u{212A}"]
        #expect(try await library.scope(of: query, periods: [period], withPictures: false)?.entries.isEmpty == true)
    }

    @Test func lateSpansAndEndsChangeThePeriod() async throws {
        let library = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test", model: "Test")
        let period = DateInterval(start: date(10), end: date(20))
        func entries() async throws -> Int? {
            try await library.scope(of: SearchQuery(text: "harbor"), periods: [period], withPictures: false)?.entries.count
        }
        #expect(try await entries() == 0)
        let value = WindowValue(bundleID: "app", applicationName: "App", title: "harbor", url: nil, displayID: 1, frame: nil, isFront: true)
        let window = StateReading(kind: SpanRecord.windowKind, value: value)
        let span = SpanRecord(
            kind: window.kind, deviceID: device, startDate: start, endDate: nil, resolution: 0, identifier: nil, value: window.value, source: "test"
        )
        let open = try await library.recordActivity(.init(starts: [(window, span)]), deviceID: device, open: [:], after: nil)
        #expect(try await entries() == 1)
        _ = try await library.recordActivity(.init(ends: [(window, date(10), 0)]), deviceID: device, open: open.ids, after: open.commit)
        #expect(try await entries() == 0)
    }

    @Test func rollingBackAnUnrelatedWriteAlsoForgetsUncommittedMatches() async throws {
        let library = try await makeLibrary()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        try database.execute("CREATE TRIGGER refuse BEFORE INSERT ON frame WHEN NEW.id = 2 BEGIN SELECT RAISE(ROLLBACK, 'refused'); END")
        let period = DateInterval(start: start, end: date(2))
        func entries() async throws -> Int? {
            try await library.scope(of: SearchQuery(text: "harbor"), periods: [period], withPictures: false)?.entries.count
        }
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.setReading(reading("harbor"), forFrame: 1)
        #expect(try await entries() == 1)
        await #expect(throws: (any Error).self) {
            try await library.insert(FrameRecord(id: 2, date: date(4), chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        }
        #expect(try await entries() == 0)
    }
}
