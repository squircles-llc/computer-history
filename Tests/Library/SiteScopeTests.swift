import Foundation
import Testing
@testable import App

/// A search kept to sites finds only what windows in front showing their pages held.
@Suite(.temporaryFolder) struct SiteScopeTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// A browser with three pages in front one after another and a note app, each window with
    /// one frame that reads `budget` and words of its own; then the text of the browser's
    /// window read while each of the first two pages was in front.
    private func makeLibrary() async throws -> Library {
        let directory = TemporaryFolder.current.appending(path: "SiteScopeTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let windows: [(bundleID: String, url: String?, words: String)] = [
            ("com.example.browser", "https://www.example.org/plans", "budget harbor"),
            ("com.example.browser", "https://news.example.net/today", "budget lighthouse"),
            ("com.example.notes", nil, "budget notes"),
            ("com.example.browser", "https://www.example.org/later", "budget keeper"),
        ]
        for (index, window) in windows.enumerated() {
            let id = Int64(index + 1)
            let value = WindowValue(
                bundleID: window.bundleID, applicationName: "App", title: nil, url: window.url, document: nil, displayID: 1, frame: nil, isFront: true
            )
            try await library.insert(SpanRecord(
                id: id, kind: SpanRecord.windowKind, deviceID: device, startDate: date(Double(index) * 1000), endDate: date(Double(index) * 1000 + 900),
                resolution: 0, identifier: nil, value: StateReading.encoded(value), source: "test"
            ))
            try await library.insert(FrameRecord(id: id, date: date(Double(index) * 1000 + 10), chunkID: 1, chunkIndex: index, windowSpanID: id))
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: window.words)]), forFrame: id)
        }
        try await library.sealChunk(id: 1, frameCount: windows.count, byteCount: 1)
        for (offset, words) in [(TimeInterval(100), "mooring mast"), (1100, "anchor cable")] {
            let value = WindowContentValue(bundleID: "com.example.browser", reading: nil, elementCount: 1, isTruncated: nil)
            _ = try await library.insert(SpanRecord(
                kind: WindowContentSource.kind, deviceID: device, startDate: date(offset), endDate: date(offset + 50), resolution: 5,
                identifier: nil, value: StateReading.encoded(value), source: "test"
            ), text: TextReading(windowLines: ["StaticText: \(words)"]))
        }
        return library
    }

    @Test(.timeLimit(.minutes(1))) func aSiteKeepsResultsToItsPages() async throws {
        let library = try await makeLibrary()
        #expect(Set(try await library.search(SearchQuery(text: "budget")).map(\.frame?.id)) == [1, 2, 3, 4])
        #expect(Set(try await library.search(SearchQuery(text: "budget", hosts: ["www.example.org"])).map(\.frame?.id)) == [1, 4])
        // Several sites: any of them.
        #expect(Set(try await library.search(SearchQuery(text: "budget", hosts: ["www.example.org", "news.example.net"])).map(\.frame?.id)) == [1, 2, 4])
        // Apps and sites both hold.
        #expect(try await library.search(SearchQuery(text: "budget", bundleIDs: ["com.example.notes"], hosts: ["www.example.org"])).isEmpty)
        #expect(Set(try await library.search(SearchQuery(text: "budget", bundleIDs: ["com.example.browser"], hosts: ["news.example.net"])).map(\.frame?.id)) == [2])
        // With a period.
        let early = DateInterval(start: start, end: date(500))
        #expect(try await library.search(SearchQuery(text: "budget", hosts: ["www.example.org"], period: early)).map(\.frame?.id) == [1])
        // A site alone gives the latest frame of each stretch its pages were in front.
        #expect(try await library.search(SearchQuery(hosts: ["www.example.org"])).map(\.frame?.id) == [4, 1])
        // A marker in a site's window.
        try await library.addMarker(at: date(1015))
        #expect(try await library.search(SearchQuery(hosts: ["news.example.net"], isLimitedToMarked: true)).map(\.frame?.id) == [2])
        #expect(try await library.search(SearchQuery(hosts: ["www.example.org"], isLimitedToMarked: true)).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aWindowsTextIsOfTheSiteInFrontWhenItWasRead() async throws {
        let library = try await makeLibrary()
        #expect(try await library.search(SearchQuery(text: "mast", hosts: ["www.example.org"])).isEmpty == false)
        #expect(try await library.search(SearchQuery(text: "mast", hosts: ["news.example.net"])).isEmpty)
        #expect(try await library.search(SearchQuery(text: "cable", hosts: ["news.example.net"])).isEmpty == false)
        #expect(try await library.search(SearchQuery(text: "cable", hosts: ["www.example.org"])).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func textBetweenPagesBelongsToNeitherAndEndsBeforeTheNextFrame() async throws {
        let library = try await makeLibrary()
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let value = WindowContentValue(bundleID: "com.example.browser", reading: nil, elementCount: 1, isTruncated: nil)
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(900), endDate: date(1000), resolution: 0,
            identifier: nil, value: StateReading.encoded(value), source: "test"
        ), text: TextReading(windowLines: ["StaticText: compass"]))
        try await library.insert(FrameRecord(id: 5, date: date(1000), chunkID: 1, chunkIndex: 4, windowSpanID: 2))
        #expect(try await library.search(SearchQuery(text: "compass")).compactMap(\.frame?.id) == [1])
        for host in ["www.example.org", "news.example.net"] {
            #expect(try await library.search(SearchQuery(text: "compass", hosts: [host])).isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1))) func sitesAreListedMostRecentlyInFrontFirst() async throws {
        let library = try await makeLibrary()
        try await library.save(SiteRecord(host: "news.example.net", icon: Data([1, 2, 3]), checkedDate: start))
        let sites = try await library.sites()
        #expect(sites.map(\.host) == ["www.example.org", "news.example.net"])
        #expect(sites.map(\.icon) == [nil, Data([1, 2, 3])])
    }
}
