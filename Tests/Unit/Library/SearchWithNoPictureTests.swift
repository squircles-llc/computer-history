import AppKit
import Testing
@testable import App

/// What was said, a text a window held, a window and what played are found by search also
/// when their moment has no picture, because the screen was not recorded or because its
/// pictures were deleted. Where there is a picture, the result is the moment it shows.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SearchWithNoPictureTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func makeLibrary() async throws -> (library: Library, device: Int64) {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "SearchWithNoPicture-\(UUID().uuidString)")))
        return (library, try await library.deviceID(identifier: "test-device", model: "Test"))
    }

    private func insertWindow(
        _ id: Int64, of app: String, title: String, from first: TimeInterval, to last: TimeInterval, isPictured: Bool = false, in library: Library
    ) async throws {
        try await library.insert(frontWindow(
            id: id, bundleID: app, appName: app, windowTitle: title, url: nil, displayID: 1, startDate: date(first), endDate: date(last)
        ))
        guard isPictured else { return }
        try await library.insert(ChunkRecord(id: id, relativePath: "\(id).mov", displayID: 1, width: 10, height: 10, startDate: date(first)))
        try await library.insert(FrameRecord(id: id, date: date(first), chunkID: id, chunkIndex: 0, windowSpanID: id))
        try await library.sealChunk(id: id, frameCount: 1, byteCount: 1)
    }

    private func say(_ text: String, from first: TimeInterval, to last: TimeInterval, device: Int64, in library: Library) async throws {
        let sound = try await library.beginSound(.microphone, at: date(first))
        try await library.endSound(id: sound.id, at: date(last), byteCount: 1)
        try await library.storeTestSpeech([HeardSpeech(startDate: date(first), endDate: date(last), text: text)], forSound: sound.id, deviceID: device)
    }

    @Test func whatWasSaidIsFoundWithNoPicture() async throws {
        let (library, device) = try await makeLibrary()
        try await say("The budget is final.", from: 1000, to: 1004, device: device, in: library)
        let result = try #require(try await library.search(SearchQuery(text: "budget")).first)
        #expect(result.frame == nil && result.interaction == nil)
        #expect(result.date == date(1000))
        #expect(result.reasons == [.speech])
        if case .speech = result.id {} else { Issue.record("The result is not the sentence") }
        // Within a period that does not hold it, it is not found.
        #expect(try await library.search(SearchQuery(text: "budget", period: DateInterval(start: date(0), end: date(500)))).isEmpty)

        // The same words said while the screen was recorded lead to the picture, though they
        // were said earlier.
        try await insertWindow(101, of: "com.example.notes", title: "Plan", from: 100, to: 130, isPictured: true, in: library)
        try await say("The budget is final.", from: 110, to: 114, device: device, in: library)
        #expect(try await library.search(SearchQuery(text: "budget")).map(\.frame?.id) == [101])
        try await library.close()
    }

    /// A window on screen does not say that its app spoke. The sentence is given without it,
    /// also when the window is of an excluded app.
    @Test func noWindowIsNamedWithWhatWasSaidWithNoPicture() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.bank", title: "Account", from: 990, to: 1010, in: library)
        try await say("The budget is final.", from: 1000, to: 1004, device: device, in: library)
        for apps in [[], ["com.example.bank"]] as [Set<String>] {
            try await Library.$hiddenApps.withValue(ExcludedApps(apps)) {
                let found = try await library.search(SearchQuery(text: "budget"))
                let given = try await library.read { try AgentGate().pass(found, limit: 10, in: $0) }
                #expect(given.map(\.item.date) == [date(1000)])
                #expect(given.map(\.item.bundleID) == [nil])
            }
        }
        try await library.close()
    }

    /// Another window came to the front and no picture of it was taken. The picture of the
    /// window before it does not stand in for it.
    @Test func aWindowWithNoPictureIsNotShownByTheOneBeforeIt() async throws {
        let (library, _) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.notes", title: "Plan", from: 0, to: 10, isPictured: true, in: library)
        try await insertWindow(201, of: "com.example.mail", title: "Hawfinch", from: 10, to: 20, in: library)
        let result = try #require(try await library.search(SearchQuery(text: "hawfinch")).first)
        #expect(result.frame == nil && result.bundleID == "com.example.mail" && result.date == date(10))
        try await library.close()
    }

    /// The window went on behind another app's, which has a picture of the instant it came.
    /// The time it was in front is still found.
    @Test func aWindowIsFoundInFrontThoughItWentOnBehindAPicture() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.editor", title: "Hawfinch", from: 0, to: 10, in: library)
        let behind = WindowValue(
            bundleID: "com.example.editor", applicationName: "Editor", title: "Hawfinch", url: nil, document: nil, displayID: 1, frame: nil, isFront: false
        )
        try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: date(10), endDate: date(20), resolution: 0, identifier: nil,
            value: StateReading.encoded(behind), source: "test"
        ))
        try await insertWindow(201, of: "com.example.mail", title: "Plan", from: 10, to: 20, isPictured: true, in: library)
        let found = try await library.search(SearchQuery(text: "hawfinch"))
        #expect(found.map(\.frame?.id) == [nil])
        #expect(found.map(\.date) == [date(0)])
        try await library.close()
    }

    /// The time in front has a picture, from before the period searched. The later time behind
    /// another window has none, and is found.
    @Test func aTimeWithAPictureOutsideThePeriodHidesNoOther() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(201, of: "com.example.editor", title: "Hawfinch", from: 5, to: 15, isPictured: true, in: library)
        let behind = WindowValue(
            bundleID: "com.example.reader", applicationName: "Reader", title: "Hawfinch", url: nil, document: nil, displayID: 1, frame: nil, isFront: false
        )
        try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: date(20), endDate: date(30), resolution: 0, identifier: nil,
            value: StateReading.encoded(behind), source: "test"
        ))
        var query = SearchQuery(text: "hawfinch")
        query.period = DateInterval(start: date(10), end: date(30))
        let found = try await library.search(query)
        #expect(found.map(\.frame?.id) == [nil])
        #expect(found.map(\.date) == [date(20)])
        try await library.close()
    }

    /// The picture of a moment can be looked at once its movie is complete, and nothing
    /// stands in for it until then. A movie of another time says nothing of the moment.
    @Test func aPictureStillBeingWrittenIsWaitedFor() async throws {
        let (library, device) = try await makeLibrary()
        try await say("The budget is final.", from: 90, to: 94, device: device, in: library)
        try await library.insert(frontWindow(
            id: 101, bundleID: "com.example.notes", appName: "Notes", windowTitle: "Hawfinch", url: nil, displayID: 1, startDate: date(100), endDate: date(200)
        ))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(100)))
        try await library.insert(FrameRecord(id: 1, date: date(101), chunkID: 1, chunkIndex: 0, windowSpanID: 101))
        #expect(try await library.search(SearchQuery(text: "hawfinch")).isEmpty)
        #expect(try await library.search(SearchQuery(text: "budget")).map(\.date) == [date(90)])
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        #expect(try await library.search(SearchQuery(text: "hawfinch")).map(\.frame?.id) == [1])
        try await library.close()
    }

    /// What was said and what a window held at the same time is one moment.
    @Test func aMomentWithNoPictureIsFoundOnce() async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(1000), endDate: date(1060), resolution: 5, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "com.example.notes", reading: nil, elementCount: 1, isTruncated: nil)), source: "test"
        ), text: TextReading(windowLines: ["StaticText: The budget is final."]))
        try await say("The budget is final.", from: 1000, to: 1004, device: device, in: library)
        let once = try await library.search(SearchQuery(text: "budget"))
        #expect(once.map(\.date) == [date(1000)])
        #expect(once.first?.others.map(\.date) == [date(1000)])
        #expect(try await library.search(SearchQuery(text: "budget"), limit: 2).map(\.date) == [date(1000)])
        try await library.close()
    }

    /// The text of a window began to be held while the window was in front, and its own
    /// pictures are gone; the next window has one.
    @Test func aWindowAndItsTextAreFoundOnceTheirPictureIsDeleted() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.editor", title: "Zeppelin Voyage", from: 0, to: 600, isPictured: true, in: library)
        let described = try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(300), endDate: date(900), resolution: 5, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "com.example.editor", reading: nil, elementCount: 1, isTruncated: nil)), source: "test"
        ), text: TextReading(windowLines: ["StaticText: The mooring mast stands in the harbor"]))
        try await insertWindow(201, of: "com.example.mail", title: "Inbox", from: 600, to: 1200, isPictured: true, in: library)
        #expect(try await library.search(SearchQuery(text: "mooring")).map(\.frame?.id) == [101])
        #expect(try await library.search(SearchQuery(text: "zeppelin")).map(\.frame?.id) == [101])

        // The window lasts past the date, so it stays; its movie goes.
        try await library.purge(before: date(500)).requireComplete()
        #expect(try await library.frame(id: 101) == nil)
        let text = try #require(try await library.search(SearchQuery(text: "mooring")).first)
        #expect(text.frame == nil && text.id == .span(described))
        #expect(text.bundleID == "com.example.editor" && text.date == date(500))
        #expect(text.reasons == [.hiddenWindowText])
        let window = try #require(try await library.search(SearchQuery(text: "zeppelin")).first)
        #expect(window.frame == nil && window.bundleID == "com.example.editor")
        for word in ["mooring", "zeppelin"] {
            #expect(try await library.search(SearchQuery(text: word, bundleIDs: ["com.example.mail"])).isEmpty)
            try await Library.$hiddenApps.withValue(ExcludedApps(["com.example.editor"])) {
                let found = try await library.search(SearchQuery(text: word))
                #expect(found.isEmpty)
            }
        }
        #expect(try await library.search(SearchQuery(text: "inbox")).map(\.frame?.id) == [201])
        try await library.close()
    }

    /// A song that played while the screen was not recorded does not borrow a picture taken
    /// before the interruption.
    @Test func whatPlayedDuringAnInterruptionHasNoPictureFromBeforeIt() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.notes", title: "Plan", from: 0, to: 100, isPictured: true, in: library)
        try await library.insert(SpanRecord(
            kind: SessionStateSource.displaysAsleepKind, deviceID: device, startDate: date(100), endDate: date(4000), resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        let play = NowPlayingValue(bundleID: "com.example.player", title: "Hawfinch", artist: "Singer", album: "Album")
        let played = try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: date(2000), endDate: date(2200), resolution: 0, identifier: "1",
            value: StateReading.encoded(play), source: "test"
        ))
        let result = try #require(try await library.search(SearchQuery(text: "hawfinch")).first)
        #expect(result.id == .span(played) && result.frame == nil)
        #expect(result.date == date(2000) && result.reasons == [.nowPlaying])
        try await library.close()
    }

    /// What played is found when the search is kept to the app that played it. What a
    /// browser's media process plays is the browser's. A site cannot be told of it.
    @Test func whatPlayedIsFoundWithinItsApp() async throws {
        let (library, device) = try await makeLibrary()
        for (first, play) in [
            (2000.0, NowPlayingValue(bundleID: "com.example.player", title: "Hawfinch", artist: "Singer")),
            (3000.0, NowPlayingValue(bundleID: "com.example.media", parentBundleID: "com.example.browser", title: "Goldcrest", artist: "Singer")),
        ] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: date(first), endDate: date(first + 200), resolution: 0, identifier: "1",
                value: StateReading.encoded(play), source: "test"
            ))
        }
        // The browser itself plays while a page of the site is in front.
        try await library.insert(frontWindow(
            id: 301, bundleID: "com.example.browser", appName: "Browser", windowTitle: "Page", url: "https://www.example.org/", displayID: 1,
            startDate: date(5000), endDate: date(5200)
        ))
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: date(5010), endDate: date(5100), resolution: 0, identifier: "2",
            value: StateReading.encoded(NowPlayingValue(bundleID: "com.example.browser", title: "Ortolan", artist: "Singer")), source: "test"
        ))
        func found(_ text: String, _ apps: Set<String>, _ hosts: Set<String> = []) async throws -> [Date] {
            try await library.search(SearchQuery(text: text, bundleIDs: apps, hosts: hosts)).map(\.date)
        }
        for hidden in [nil, ExcludedApps(["com.example.bank"])] {
            try await Library.$hiddenApps.withValue(hidden) { () async throws -> Void in
                #expect(try await found("hawfinch", ["com.example.player"]) == [date(2000)])
                #expect(try await found("hawfinch", ["com.example.browser"]).isEmpty)
                #expect(try await found("goldcrest", ["com.example.browser"]) == [date(3000)])
                #expect(try await found("goldcrest", ["com.example.player"]).isEmpty)
                #expect(try await found("ortolan", ["com.example.browser"]).isEmpty == false)
                #expect(try await found("ortolan", ["com.example.browser"], ["www.example.org"]).isEmpty)
                let earlier = SearchQuery(text: "hawfinch", bundleIDs: ["com.example.player"], period: DateInterval(start: date(0), end: date(100)))
                #expect(try await library.search(earlier).isEmpty)
            }
        }
        // An app that may not be seen hides what it played, whichever process played it.
        try await Library.$hiddenApps.withValue(ExcludedApps(["com.example.browser"])) { () async throws -> Void in
            #expect(try await library.search(SearchQuery(text: "goldcrest", bundleIDs: ["com.example.browser"])).isEmpty)
        }
        try await library.close()
    }

    /// A sentence said just after deleted recordings, while the screen had not changed since
    /// before them, is found: with no picture, whether the picture before them is left or not.
    @Test(arguments: [false, true]) func whatWasSaidJustAfterADeletionIsFound(isStretch: Bool) async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.notes", title: "Plan", from: 0, to: 600, isPictured: true, in: library)
        try await say("The budget is final.", from: 501.5, to: 504, device: device, in: library)
        #expect(try await library.search(SearchQuery(text: "budget")).map(\.frame?.id) == [101])
        if isStretch {
            let request = try #require(try await library.requestDeletion(from: date(400), to: date(500)))
            try #require(try await library.runDeletions()[request]).requireComplete()
        } else {
            try await library.purge(before: date(500)).requireComplete()
        }
        #expect(try await (library.frame(id: 101) != nil) == isStretch)
        let result = try #require(try await library.search(SearchQuery(text: "budget")).first)
        #expect(result.frame == nil && result.date == date(501.5))
        try await library.close()
    }

    /// A song that went on over a picture from before the period searched is found with it.
    @Test func whatPlayedOverAnOldPictureIsFoundInAPeriod() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.notes", title: "Plan", from: 0, to: 100, isPictured: true, in: library)
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: date(10), endDate: date(50), resolution: 0, identifier: "1",
            value: StateReading.encoded(NowPlayingValue(bundleID: "com.example.player", title: "Hawfinch", artist: "Singer")), source: "test"
        ))
        let found = try await library.search(SearchQuery(text: "hawfinch", bundleIDs: ["com.example.player"], period: DateInterval(start: date(20), end: date(30))))
        #expect(found.map(\.frame?.id) == [101])
        #expect(found.map(\.date) == [date(20)])
        try await library.close()
    }

    /// A marker keeps its moment also when there is no picture of it. The picture from before
    /// an interruption does not stand in for it, however short the interruption was.
    @Test func aMarkerWithNoPictureIsFound() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.notes", title: "Plan", from: 0, to: 100, isPictured: true, in: library)
        try await library.insert(SpanRecord(
            kind: SessionStateSource.displaysAsleepKind, deviceID: device, startDate: date(100), endDate: date(130), resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        // The display slept again before the next window, of which no picture was taken.
        try await library.insert(SpanRecord(
            kind: SessionStateSource.displaysAsleepKind, deviceID: device, startDate: date(900), endDate: date(1000), resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        try await insertWindow(201, of: "com.example.mail", title: "Hawfinch", from: 1000, to: 1100, in: library)
        for seconds in [50.0, 110, 120, 1050] { try await library.addMarker(at: date(seconds)) }
        func marked(_ text: String = "", apps: Set<String> = []) async throws -> [SearchResult] {
            try await library.search(SearchQuery(text: text, bundleIDs: apps, isLimitedToMarked: true))
        }
        let all = try await marked()
        #expect(all.map(\.date) == [date(1050), date(120), date(110), date(50)])
        #expect(all.map(\.frame?.id) == [nil, nil, nil, 101])
        #expect(all.map(\.bundleID) == ["com.example.mail", nil, nil, nil])
        #expect(try await marked("hawfinch").map(\.date) == [date(1050)])
        #expect(try await marked("plan").map(\.date) == [date(50)])
        #expect(try await marked(apps: ["com.example.mail"]).map(\.date) == [date(1050)])
        #expect(try await marked(apps: ["com.example.notes"]).map(\.date) == [date(50)])
        // An agent is given only those with a picture it can see.
        try await Library.$hiddenApps.withValue(ExcludedApps(["com.example.bank"])) { () async throws -> Void in
            #expect(try await marked().map(\.date) == [date(50)])
        }
        try await library.close()
    }

    /// The last time of a passage counts a later moment with no picture.
    @Test func aPassageWasLastThereWhenItWasSaidWithNoPicture() async throws {
        let (library, device) = try await makeLibrary()
        try await insertWindow(101, of: "com.example.notes", title: "Plan", from: 100, to: 130, isPictured: true, in: library)
        try await say("The budget is final.", from: 110, to: 114, device: device, in: library)
        try await say("The budget is final.", from: 5000, to: 5004, device: device, in: library)
        #expect(try await library.search(SearchQuery(text: "budget")).map(\.date) == [date(110)])
        let hash = TextReading.Passage(part: .elsewhere, text: "The budget is final.").hash
        #expect(try await library.passage(hash: hash)?.lastDate == date(5000))
        try await library.close()
    }

    @MainActor @Test func aResultWithNoPictureNamesItsAppAndSaysSo() async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(0), endDate: date(60), resolution: 5, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "com.example.notes", reading: nil, elementCount: 1, isTruncated: nil)), source: "test"
        ), text: TextReading(windowLines: ["StaticText: The mooring mast stands in the harbor"]))
        let result = try #require(try await library.search(SearchQuery(text: "mooring")).first)
        let item = SearchResultItem()
        item.configure(with: result, person: nil, image: { _ in throw CocoaError(.fileNoSuchFile) })
        let labels = item.view.descendants(ofType: NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        #expect(labels.contains("Picture Not Available"))
        #expect(labels.contains(AppCatalog.shared.name(for: "com.example.notes")))
        try await library.close()
    }
}
