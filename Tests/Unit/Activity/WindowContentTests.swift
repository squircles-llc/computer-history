import Foundation
import Testing
@testable import App

/// The text of windows, read from the accessibility tree and stored in blocks.
@Suite(.temporaryFolder) struct WindowContentTests {
    @Test func passagesElsewhereStayWhenOnePlaceChanges() {
        let lines = (0..<400).map { "line number \($0) of the document" }
        var changed = lines
        changed[200] = "a line that was rewritten"
        changed.insert("a line that was added", at: 201)
        let before = TextPassages.split(lines)
        let after = TextPassages.split(changed)
        #expect(before.joined(separator: "\n") == lines.joined(separator: "\n"))
        #expect(before.count > 6)
        #expect(before.allSatisfy { $0.count <= TextPassages.maximumLength })
        // All but the passages around the change are the same text, so they are stored once.
        #expect(Set(after).subtracting(before).count <= 2)
    }

    @Test func aLineLongerThanAPassageIsCutAtSpaces() {
        let long = (0..<600).map { "word\($0)" }.joined(separator: " ")
        let pieces = TextPassages.breakingLongLines(["short", long])
        #expect(pieces.count > 3 && pieces[0] == "short")
        #expect(pieces.allSatisfy { $0.count <= TextPassages.maximumLength })
        #expect(pieces.dropFirst().joined() == long)
    }

    @Test(.timeLimit(.minutes(1))) func aReadingAndItsPassagesAreStoredOnceAndGoWithTheirSpan() async throws {
        let directory = TemporaryFolder.current.appending(path: "WindowContentTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        func reading(_ texts: [String]) -> TextReading {
            TextReading(source: .accessibility, passages: texts.map { TextReading.Passage(part: .frontWindow, text: $0) })
        }
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        /// Stores a span of the window's text and returns the reading the library named in it.
        func store(_ text: TextReading, from start: TimeInterval, to end: TimeInterval) async throws -> Int64 {
            let value = WindowContentValue(bundleID: "com.example.editor", reading: nil, elementCount: 3, isTruncated: nil)
            let id = try await library.insert(SpanRecord(
                kind: WindowContentSource.kind, deviceID: device, startDate: date.addingTimeInterval(start), endDate: date.addingTimeInterval(end),
                resolution: 5, identifier: nil, value: StateReading.encoded(value), source: "test"
            ), text: text)
            let span = try #require(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [WindowContentSource.kind]).first { $0.id == id })
            return try #require(try JSONDecoder().decode(WindowContentValue.self, from: Data(span.value.utf8)).reading)
        }
        let first = try await store(reading(["alpha", "beta"]), from: 0, to: 10)
        let second = try await store(reading(["beta", "gamma", "alpha"]), from: -30, to: -20)
        #expect(try await store(reading(["alpha", "beta"]), from: -50, to: -40) == first)
        #expect(second != first)
        #expect(try await library.reading(id: second) == reading(["beta", "gamma", "alpha"]))
        // Seven passages were named and three are kept, each an entry.
        #expect(try await library.entryCount(after: 0) == 3)

        // Deleting old recordings keeps the reading a remaining span names and drops the rest.
        try await library.purge(before: date).requireComplete()
        #expect(try await library.reading(id: first) != nil)
        #expect(try await library.reading(id: second) == nil)
        #expect(try await library.entryCount(after: 0) == 2)
        try await library.purge(before: date.addingTimeInterval(60)).requireComplete()
        #expect(try await library.reading(id: first) == nil)
        #expect(try await library.entryCount(after: 0) == 0)
    }

    @Test func aWindowIsReadAgainOnlyWhenItMayHaveChanged() {
        // Input since the last read: read again.
        #expect(WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.05, sinceLastInput: 1))
        // Nobody touched the Mac: wait, but not for ever.
        #expect(!WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.05, sinceLastInput: 20))
        #expect(WindowContentSource.isDue(sinceLastRead: 30, lastDuration: 0.05, sinceLastInput: 300))
        // An app that took long to answer is asked less often.
        #expect(!WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.3, sinceLastInput: 1))
        #expect(WindowContentSource.isDue(sinceLastRead: 12, lastDuration: 0.3, sinceLastInput: 1))
        // A new page is read while nobody touches the Mac too, but a slow app is still left alone.
        #expect(WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.05, sinceLastInput: 20, isKnownToChange: true))
        #expect(!WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.3, sinceLastInput: 20, isKnownToChange: true))
    }

    /// The text of one tab must not stand for the next, and a clock in a title is no new page.
    @Test func aWindowGoesOnToAnotherPageByItsDocumentOrElseItsTitle() {
        let page = AccessibilityWindow(id: 1, title: "Inbox (1)", document: "https://example.com/inbox")
        #expect(!AccessibilityWindow(id: 1, title: "Inbox (2)", document: "https://example.com/inbox").showsOtherPage(than: page))
        #expect(AccessibilityWindow(id: 1, title: "Inbox (1)", document: "https://example.com/sent").showsOtherPage(than: page))
        #expect(AccessibilityWindow(id: 1, title: "Inbox (1)").showsOtherPage(than: page))
        let channel = AccessibilityWindow(id: 1, title: "design")
        #expect(AccessibilityWindow(id: 1, title: "team").showsOtherPage(than: channel))
        #expect(!channel.showsOtherPage(than: channel))
    }

    /// A page that is filled in after its first reads is read until it had the time to load.
    @Test func aNewDocumentIsReadUntilItHadTheTimeToLoad() {
        let first = WindowContentSource.newDocumentUptime(isOfNewDocument: true, earlier: nil, now: 100)
        #expect(first == 100)
        let second = WindowContentSource.newDocumentUptime(isOfNewDocument: false, earlier: first, now: 101)
        #expect(second == 100)
        #expect(WindowContentSource.newDocumentUptime(isOfNewDocument: false, earlier: second, now: 105) == nil)
        #expect(WindowContentSource.newDocumentUptime(isOfNewDocument: true, earlier: second, now: 105) == 105)
        #expect(WindowContentSource.newDocumentUptime(isOfNewDocument: false, earlier: nil, now: 101) == nil)
    }

    /// Chrome can name the page before as the window's document for seconds after another page
    /// is there. The page counts at once, and the document that follows it is no other page.
    @Test func aPageCountsBeforeTheDocumentThatFollowsIt() {
        let first = "https://example.com/harbor", second = "https://example.com/lapwing"
        let before = AccessibilityWindow(id: 1, title: "Harbor", document: first, page: first)
        let ahead = AccessibilityWindow(id: 1, title: "Lapwing", document: first, page: second)
        #expect(ahead.showsOtherPage(than: before) && ahead.showsOtherDocument(than: before))
        let after = AccessibilityWindow(id: 1, title: "Lapwing", document: second, page: second)
        #expect(!after.showsOtherPage(than: ahead) && !after.showsOtherDocument(than: ahead))
        // An app built on a web page shows another file at the same address.
        let editor = AccessibilityWindow(id: 1, title: "a.txt", document: "file:///tmp/a.txt", page: "app://window")
        let other = AccessibilityWindow(id: 1, title: "b.txt", document: "file:///tmp/b.txt", page: "app://window")
        #expect(other.showsOtherPage(than: editor) && other.showsOtherDocument(than: editor))
    }

    /// Safari's windows say no document. The address of the page tells that another one is there,
    /// which can still be loading; a title that changes alone does not.
    @Test func aWindowWithNoDocumentGoesOnByItsWebPage() {
        func window(_ title: String, _ page: String?) -> AccessibilityWindow { AccessibilityWindow(id: 1, title: title, page: page) }
        let page = window("Harbor", "https://example.com/harbor")
        for other in [window("Harbor", "https://example.com/lapwing"), window("Lapwing", "https://example.com/lapwing")] {
            #expect(other.showsOtherPage(than: page) && other.showsOtherDocument(than: page))
        }
        // An app that shows all it has at one address goes on by its title.
        let next = window("Lapwing", "https://example.com/harbor")
        #expect(next.showsOtherPage(than: page) && !next.showsOtherDocument(than: page))
        // The page before is gone and the next is not there yet: it can still be loading.
        let gone = window("Lapwing", nil)
        #expect(gone.showsOtherPage(than: page) && gone.showsOtherDocument(than: page))
        // An address that was not found says nothing.
        #expect(!window("Harbor", nil).showsOtherPage(than: page) && !page.showsOtherPage(than: window("Harbor", nil)))
        let named = AccessibilityWindow(id: 1, title: "Harbor", document: "https://example.com/harbor")
        #expect(AccessibilityWindow(id: 1, title: "Harbor", document: "https://example.com/sent").showsOtherDocument(than: named))
        #expect(!named.showsOtherDocument(than: named))
    }
}

/// Search over the text of windows.
@Suite(.temporaryFolder) struct WindowTextSearchTests {
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

    /// A window is found by its title, by the address of its page and by its document,
    /// at the last frame it was in front, whatever the frame's own text says.
    @Test(.timeLimit(.minutes(1))) func aWindowIsFoundByItsAddressAndItsDocument() async throws {
        let directory = TemporaryFolder.current.appending(path: "WindowTextSearchTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        func window(_ id: Int64, title: String, url: String? = nil, document: String? = nil, from start: TimeInterval) async throws {
            let value = WindowValue(
                bundleID: "com.example.browser", applicationName: "Browser", title: title, url: url, document: document,
                displayID: 1, frame: nil, isFront: true
            )
            try await library.insert(SpanRecord(
                id: id, kind: SpanRecord.windowKind, deviceID: device, startDate: date(start), endDate: date(start + 900), resolution: 0,
                identifier: nil, value: StateReading.encoded(value), source: "test"
            ))
        }
        try await window(1, title: "Airships", url: "https://example.org/wiki/Zeppelin_LZ_129?section=history", from: 0)
        try await window(2, title: "Notes", document: "file:///Users/someone/Documents/Mooring%20plan.txt", from: 1000)
        try await window(3, title: "Untitled", from: 2000)
        for (id, span) in [(Int64(1), Int64(1)), (2, 1), (3, 2), (4, 3)] {
            try await library.insert(FrameRecord(
                id: id, date: date(Double(span - 1) * 1000 + Double(id) * 10), chunkID: 1, chunkIndex: Int(id) - 1, windowSpanID: span
            ))
        }
        try await library.sealChunk(id: 1, frameCount: 4, byteCount: 1)

        // The span names the reading of its description.
        let stored = try #require(try await library.spans(from: date(0), to: date(10), kinds: [SpanRecord.windowKind]).first)
        let named = try #require(try JSONDecoder().decode(WindowValue.self, from: Data(stored.value.utf8)).reading)
        #expect(try await library.reading(id: named)?.passages.map(\.part) == [.title, .address])
        // The last frame of the window stands for it.
        #expect(try await library.search(SearchQuery(text: "example.org")).map(\.frame?.id) == [2])
        #expect(try await library.search(SearchQuery(text: "zeppelin history")).map(\.frame?.id) == [2])
        #expect(try await library.search(SearchQuery(text: "airships")).map(\.frame?.id) == [2])
        #expect(try await library.search(SearchQuery(text: "mooring plan")).map(\.frame?.id) == [3])
        #expect(try await library.search(SearchQuery(text: "example.org", bundleIDs: ["com.example.other"])).isEmpty)
        // A marker in the window's time is found by the address as well.
        try await library.addMarker(at: date(25))
        #expect(try await library.search(SearchQuery(text: "zeppelin", isLimitedToMarked: true)).map(\.frame?.id) == [2])
        #expect(try await library.search(SearchQuery(text: "mooring", isLimitedToMarked: true)).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func textOfAWindowLeadsToTheMomentItWasThere() async throws {
        let directory = TemporaryFolder.current.appending(path: "WindowTextSearchTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
        for id in [Int64(1), 2, 3] {
            try await library.insert(FrameRecord(id: id, date: date(Double(id) * 400), chunkID: 1, chunkIndex: Int(id) - 1, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: 1)
        // On screen in frame 1; in a window, out of view, when frames 2 and 3 were taken.
        let content = FrameContent(lines: [FrameContent.Line(text: "The zeppelin landed", box: CGRect(x: 0, y: 0, width: 0.1, height: 0.1))])
        try await library.setReading(content.reading, forFrame: 1)
        // Later a window held the word out of view, from before frame 2 until after frame 3.
        let far = (0..<60).map { "StaticText: filler line number \($0) of a long page" }
        let text = TextReading(windowLines: ["StaticText: A paragraph far down about the zeppelin"] + far + ["StaticText: and its mooring mast"])
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let value = WindowContentValue(bundleID: "com.example.browser", reading: nil, elementCount: 62, isTruncated: nil)
        _ = try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(500), endDate: date(1210), resolution: 5,
            identifier: nil, value: StateReading.encoded(value), source: "test"
        ), text: text)
        try await library.addMarker(at: date(1205))

        let both = try await library.search(SearchQuery(text: "zeppelin"))
        try #require(Set(both.map(\.frame?.id)) == [1, 3])
        // Lines are marked where the frame shows the word: in frame 1, not in frame 3.
        #expect(both.first { $0.frame?.id == 1 }?.matches.count == 1)
        #expect(both.first { $0.frame?.id == 3 }?.matches.isEmpty == true)
        // Words that were never on screen are found too, also when they stood far apart.
        #expect(try await library.search(SearchQuery(text: "mooring mast")).map(\.frame?.id) == [3])
        #expect(try await library.search(SearchQuery(text: "paragraph mooring")).map(\.frame?.id) == [3])
        // A moment at a marker is found by what its window held, and only by that.
        #expect(try await library.search(SearchQuery(text: "mooring", isLimitedToMarked: true)).map(\.frame?.id) == [3])
        #expect(try await library.search(SearchQuery(text: "landed", isLimitedToMarked: true)).isEmpty)
        #expect(try await library.search(SearchQuery(text: "zeppelin", bundleIDs: ["com.example.browser"])).map(\.frame?.id) == [3])
        #expect(try await library.search(SearchQuery(text: "submarine")).isEmpty)
    }
}
