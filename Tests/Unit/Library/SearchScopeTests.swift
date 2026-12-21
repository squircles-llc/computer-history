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

    @Test func aSearchSnapshotKeepsTheSameViewWithoutCommittingPendingWrites() throws {
        try FileManager.default.createDirectory(at: TemporaryFolder.current, withIntermediateDirectories: true)
        let file = TemporaryFolder.current.appending(path: "snapshot.sqlite")
        let reader = try SQLiteDatabase(url: file)
        try reader.execute("PRAGMA journal_mode = WAL; CREATE TABLE item (id INTEGER PRIMARY KEY)")
        let writer = try SQLiteDatabase(url: file)
        func items() throws -> [Int64] { try reader.query("SELECT id FROM item ORDER BY id") { $0.integer(0) } }
        func interruptRead() throws {
            try reader.readSnapshot {
                _ = try items()
                throw CancellationError()
            }
        }
        try reader.readSnapshot {
            #expect(try items().isEmpty)
            try writer.execute("INSERT INTO item VALUES (1)")
            #expect(try items().isEmpty)
        }
        #expect(try items() == [1])
        #expect(throws: CancellationError.self) { try interruptRead() }
        #expect(reader.isAutocommit)
        try reader.transaction {
            try reader.execute("INSERT INTO item VALUES (2)")
            #expect(throws: CancellationError.self) { try interruptRead() }
            #expect(try reader.readSnapshot { try items() } == [1, 2])
            #expect(!reader.isAutocommit)
        }
        #expect(try items() == [1, 2])
    }

    @Test func aPeriodSearchOrdersTheLatestPermittedFrameIDsByTheirDates() async throws {
        let library = try await makeLibrary()
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 2, width: 10, height: 10, startDate: start))
        try await library.insert(ChunkRecord(id: 3, relativePath: "3.mov", displayID: 1, width: 10, height: 10, startDate: date(101)))
        for id in 1...2 {
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: "editor", appName: "Editor", windowTitle: "Window \(id)", url: nil,
                displayID: UInt32(id), startDate: start, endDate: date(120)
            ))
        }
        // The last insert for window 1 predates the picture of window 2.
        try await library.insert(FrameRecord(id: 1, date: date(100), chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(70), chunkID: 1, chunkIndex: 1, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 3, date: date(90), chunkID: 2, chunkIndex: 0, windowSpanID: 2))
        try await library.insert(FrameRecord(id: 4, date: date(105), chunkID: 3, chunkIndex: 0, windowSpanID: 1))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        let period = DateInterval(start: date(70), end: date(105))
        var query = SearchQuery(period: period)
        #expect(try await library.search(query, limit: 1, hiding: ["private"]).map(\.id) == [.frame(3)])
        #expect(try await library.search(query, hiding: ["private"]).map(\.id) == [.frame(3), .frame(2)])
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let behind = WindowValue(
            bundleID: "Private", applicationName: "Private", title: nil, url: nil, displayID: 2, frame: nil, isFront: false
        )
        for (first, last) in [(70.0, 71.0), (89.75, 90.0), (89.0, 89.875)] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.windowKind, deviceID: device, startDate: date(first), endDate: date(last),
                resolution: 0, identifier: nil, value: StateReading.encoded(behind), source: "test"
            ))
        }
        #expect(try await library.search(query, limit: 1, hiding: ["private"]).map(\.id) == [.frame(1)])
        let permitted = try await library.search(query, hiding: ["private"]).compactMap(\.frame)
        #expect(permitted.map(\.id) == [1, 3])
        #expect(permitted.map(\.date) == [date(100), date(90)])
        #expect(permitted.compactMap(\.displayID) == [1, 2])
        query.period = DateInterval(start: date(71), end: date(90))
        #expect(try await library.search(query, limit: 1, hiding: ["private"]).map(\.id) == [.frame(3)])
        #expect(try await library.search(query, limit: 1, hiding: ["editor"]).isEmpty)
        query.period = DateInterval(start: date(70), end: date(70))
        #expect(try await library.search(query, hiding: ["private"]).isEmpty)
        #expect(try await library.search(query).map(\.id) == [.frame(2)])
    }

    @Test func aDatePageIncludesBothEndsAndSkipsAdjacentAndOverlappingExclusions() async throws {
        let library = try await makeLibrary()
        for id in 1...6 {
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: "editor", appName: "Editor", windowTitle: "Window \(id)", url: nil,
                displayID: 1, startDate: start, endDate: date(12)
            ))
        }
        for index in 0..<12 {
            try await library.insert(FrameRecord(
                id: Int64(index + 1), date: date(Double(index) + 0.25), chunkID: 1,
                chunkIndex: index, windowSpanID: Int64(index / 2 + 1)
            ))
        }
        try await library.sealChunk(id: 1, frameCount: 12, byteCount: 1)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let behind = WindowValue(
            bundleID: "private", applicationName: "Private", title: nil, url: nil, displayID: 2, frame: nil, isFront: false
        )
        for (first, last) in [(3.25, 5.25), (4.25, 7.25), (7.25, 8.25)] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.windowKind, deviceID: device, startDate: date(first), endDate: date(last),
                resolution: 0, identifier: nil, value: StateReading.encoded(behind), source: "test"
            ))
        }
        var query = SearchQuery(period: DateInterval(start: date(2.25), end: date(10.25)))
        #expect(try await library.search(query, limit: 2, hiding: ["private"]).map(\.id) == [.frame(11), .frame(10)])
        #expect(try await library.search(query, limit: 3, hiding: ["private"]).map(\.id) == [.frame(11), .frame(10), .frame(3)])
        query.period = DateInterval(start: date(2.25), end: date(8.25))
        #expect(try await library.search(query, limit: 2, hiding: ["private"]).map(\.id) == [.frame(9), .frame(3)])
    }

    @Test func interleavedWindowsKeepTheirPositionsAtEqualDatesAndAcrossExclusions() async throws {
        let library = try await makeLibrary()
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 2, width: 10, height: 10, startDate: start))
        for id in 1...9 {
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: "editor", appName: "Editor", windowTitle: "Window \(id)", url: nil,
                displayID: UInt32(1 + id % 2), startDate: start, endDate: date(120)
            ))
        }
        // At 98 the repeated window sorts before another winner. More
        // windows reappear below it. Two new winners tie at the cutoff.
        let newestFirst = [
            (1, 100), (2, 99), (1, 98), (3, 98), (2, 97), (4, 96), (3, 95),
            (5, 94), (4, 93), (6, 92), (7, 91), (8, 91), (9, 90)
        ]
        var counts = [0, 0]
        for (index, pair) in newestFirst.reversed().enumerated() {
            let (window, time) = pair
            let display = window % 2
            try await library.insert(FrameRecord(
                id: Int64(index + 1), date: date(Double(time)), chunkID: Int64(1 + display),
                chunkIndex: counts[display], windowSpanID: Int64(window)
            ))
            counts[display] += 1
        }
        for display in counts.indices {
            try await library.sealChunk(id: Int64(1 + display), frameCount: counts[display], byteCount: 1)
        }
        let query = SearchQuery(period: DateInterval(start: date(90), end: date(100)))
        #expect(try await library.search(query, limit: 6, hiding: ["private"]).compactMap(\.frame?.id) == [13, 12, 10, 8, 6, 4])
        var direct = query
        direct.bundleIDs = ["editor"]
        let tied = try await library.search(direct, limit: 7, hiding: ["private"]).compactMap(\.frame)
        #expect(try await library.search(query, limit: 7, hiding: ["private"]).compactMap(\.frame) == tied)

        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let behind = WindowValue(
            bundleID: "private", applicationName: "Private", title: nil, url: nil, displayID: 2, frame: nil, isFront: false
        )
        try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: date(96), endDate: date(97),
            resolution: 0, identifier: nil, value: StateReading.encoded(behind), source: "test"
        ))
        #expect(try await library.search(query, limit: 6, hiding: ["private"]).compactMap(\.frame?.id) == [13, 12, 10, 6, 5, 4])
    }

    @Test func periodAndWindowLookupsAgreeOnTiesAndOverlappingExclusions() async throws {
        let library = try await makeLibrary()
        for id in 1...9 {
            try await library.insert(frontWindow(
                id: Int64(id), bundleID: "editor", appName: "Editor", windowTitle: "Window \(id)", url: nil,
                displayID: 1, startDate: start, endDate: date(120)
            ))
        }
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let behind = WindowValue(
            bundleID: "private", applicationName: "Private", title: nil, url: nil, displayID: 1, frame: nil, isFront: false
        )
        for (first, last) in [(7, 24), (17, 32), (48, 64), (80, 120)] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.windowKind, deviceID: device, startDate: date(Double(first)), endDate: date(Double(last)),
                resolution: 0, identifier: nil, value: StateReading.encoded(behind), source: "test"
            ))
        }
        for index in 0..<180 {
            let time = index >= 171 ? 75 : (index * 47) % 113
            try await library.insert(FrameRecord(
                id: Int64(index + 1), date: date(Double(time)), chunkID: 1, chunkIndex: index, windowSpanID: Int64(index % 9 + 1)
            ))
        }
        try await library.sealChunk(id: 1, frameCount: 180, byteCount: 1)
        for (first, last) in [(0, 120), (5, 74), (7, 31), (32, 32), (40, 74), (80, 115)] {
            let period = DateInterval(start: date(Double(first)), end: date(Double(last)))
            let byDate = SearchQuery(period: period)
            var byWindow = byDate
            byWindow.bundleIDs = ["editor"]
            for limit in [1, 3, 9, 20] {
                let expected = try await library.search(byWindow, limit: limit, hiding: ["private"]).compactMap(\.frame)
                let actual = try await library.search(byDate, limit: limit, hiding: ["private"]).compactMap(\.frame)
                #expect(actual == expected)
            }
        }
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

    @Test func anAppSearchSkipsVisitsAnExcludedWindowCoveredAndKeepsTheRest() async throws {
        let library = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let behind = WindowValue(
            bundleID: "Private", applicationName: "Private", title: nil, url: nil, displayID: 1, frame: nil, isFront: false
        )
        // The excluded window outlasts the first visit, covers the end of the second,
        // ends with the third, and is still open behind the fourth, which is open too.
        let visits: [(start: Double, end: Double?, frames: [Double], hidden: (Double, Double?))] = [
            (0, 50, [10, 20], (0, 60)), (100, 150, [110, 120], (115, 160)), (200, 250, [210], (200, 250)), (300, nil, [310], (290, nil)),
        ]
        var frame: Int64 = 0
        for (index, visit) in visits.enumerated() {
            try await library.insert(frontWindow(
                id: Int64(index + 1), bundleID: "editor", appName: "Editor", windowTitle: "Window \(index)", url: nil,
                displayID: 1, startDate: date(visit.start), endDate: visit.end.map(date)
            ))
            for time in visit.frames {
                frame += 1
                try await library.insert(FrameRecord(id: frame, date: date(time), chunkID: 1, chunkIndex: Int(frame) - 1, windowSpanID: Int64(index + 1)))
            }
        }
        try await library.sealChunk(id: 1, frameCount: Int(frame), byteCount: 1)
        let query = SearchQuery(bundleIDs: ["editor"])
        #expect(try await library.search(query).map(\.id) == [.frame(6), .frame(5), .frame(4), .frame(2)])
        for visit in visits {
            try await library.insert(SpanRecord(
                kind: SpanRecord.windowKind, deviceID: device, startDate: date(visit.hidden.0), endDate: visit.hidden.1.map(date),
                resolution: 0, identifier: nil, value: StateReading.encoded(behind), source: "test"
            ))
        }
        #expect(try await library.search(query).map(\.id) == [.frame(6), .frame(5), .frame(4), .frame(2)])
        #expect(try await library.search(query, hiding: ["private"]).map(\.id) == [.frame(3)])
        #expect(try await library.search(query, limit: 1, hiding: ["private"]).map(\.id) == [.frame(3)])
    }

    /// The nearest picture to a text held before the first picture is a later one, of another
    /// moment, whether or not an excluded app is on it.
    @Test(.timeLimit(.minutes(1))) func aTextHeldBeforeAPictureOfAnExcludedAppLeadsToNoPicture() async throws {
        let library = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(0), endDate: date(10), resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "editor", reading: nil, elementCount: 1, isTruncated: nil)), source: "test"
        ), text: TextReading(source: .accessibility, passages: [.init(part: .frontWindow, text: "harbor")]))
        try await library.insert(frontWindow(
            id: 100, bundleID: "Private", appName: "Private", windowTitle: "Window", url: nil, displayID: 1, startDate: date(20), endDate: date(30)
        ))
        try await library.insert(FrameRecord(id: 1, date: date(20), chunkID: 1, chunkIndex: 0, windowSpanID: 100))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        let query = SearchQuery(text: "harbor")
        #expect(try await library.search(query).map(\.frame?.id) == [nil])
        let found = try await Library.$hiddenApps.withValue(ExcludedApps(["private"])) { try await library.search(query) }
        #expect(found.map(\.frame?.id) == [nil])
        #expect(found.map(\.bundleID) == ["editor"])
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
        let open = try await library.recordActivity(.init(starts: [(window, span, false)]), deviceID: device, open: [:], after: nil)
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
