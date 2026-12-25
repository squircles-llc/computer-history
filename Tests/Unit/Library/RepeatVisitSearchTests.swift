import CoreGraphics
import Foundation
import Testing
@testable import App

/// One page seen in several visits, hours apart. Each visit is a moment of its own that
/// search can lead to, the match is shown where the page shows it, and the copies of one
/// page do not fill the first results.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct RepeatVisitSearchTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let wholeWindow = CGRect(x: 0, y: 0, width: 1, height: 1)

    private func date(minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    /// A library with one sealed chunk, ready for frames.
    private func makeLibrary() async throws -> Library {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "RepeatVisit-\(UUID().uuidString)")))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 1000, byteCount: 0)
        return library
    }

    private func line(_ text: String, y: CGFloat, width: CGFloat = 0.4) -> FrameContent.Line {
        FrameContent.Line(text: text, box: CGRect(x: 0.1, y: y, width: width, height: 0.02))
    }

    /// A visit to a window from `first` to `last` minutes, in front.
    private func visit(_ id: Int64, title: String, app: String = "com.example.browser", from first: Double, to last: Double, in library: Library) async throws {
        try await library.insert(frontWindow(
            id: id, bundleID: app, appName: app, windowTitle: title, url: nil, displayID: 1, startDate: date(minutes: first), endDate: date(minutes: last)
        ))
    }

    /// A frame of the window `window` at `minutes`, showing `lines`.
    private func frame(_ id: Int64, of window: Int64, at minutes: Double, lines: [FrameContent.Line], in library: Library) async throws {
        try await library.insert(FrameRecord(id: id, date: date(minutes: minutes), chunkID: 1, chunkIndex: Int(id), windowSpanID: window))
        _ = try await library.setReading(FrameContent(lines: lines).partitioned(byFrontWindow: wholeWindow).reading, forFrame: id)
    }

    /// The text the app's window held, read through accessibility, from `first` to `last` minutes.
    private func windowText(_ lines: [String], app: String = "com.example.browser", from first: Double, to last: Double, in library: Library) async throws {
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(minutes: first), endDate: date(minutes: last), resolution: 5,
            identifier: nil, value: StateReading.encoded(WindowContentValue(bundleID: app, reading: nil, elementCount: lines.count, isTruncated: nil)),
            source: "test"
        ), text: TextReading(windowLines: lines))
    }

    /// Every frame a search leads to: the results and the moments grouped under them.
    private func framesReached(by results: [SearchResult]) -> Set<Int64> {
        Set(results.flatMap { [$0] + $0.others }.compactMap(\.frame?.id))
    }

    // MARK: - An earlier visit with the same text

    /// The same page, with the same text on screen, at 9:00 and at 15:00. The visit at
    /// 9:00 is a moment search can lead to, as a result or among a result's others.
    @Test func anEarlierVisitWithTheSameScreenTextIsReached() async throws {
        let library = try await makeLibrary()
        let page = [line("Hawfinch nesting survey", y: 0.1), line("Counts from the estuary reserve", y: 0.2, width: 0.5)]
        try await visit(101, title: "Survey", from: 9 * 60, to: 9 * 60 + 10, in: library)
        try await frame(1, of: 101, at: 9 * 60 + 1, lines: page, in: library)
        try await visit(201, title: "Survey", from: 15 * 60, to: 15 * 60 + 10, in: library)
        try await frame(2, of: 201, at: 15 * 60 + 1, lines: page, in: library)

        let results = try await library.search(SearchQuery(text: "hawfinch survey"))
        #expect(framesReached(by: results).contains(2))
        // Open decision: whether each visit of a page with the same text is a moment of its
        // own. A reading now leads only to its latest visit, so the visit at 9:00 is left out.
        withKnownIssue("A reading leads only to its latest visit") {
            #expect(framesReached(by: results).contains(1), "The visit at 9:00 is not reached: \(results.map { ($0.frame?.id, $0.others.map(\.frame?.id)) })")
        }
        // Limited to the morning, the earlier visit is found.
        let morning = SearchQuery(text: "hawfinch survey", period: DateInterval(start: date(minutes: 8 * 60), end: date(minutes: 10 * 60)))
        #expect(try await library.search(morning).map(\.frame?.id) == [1])
        try await library.close()
    }

    /// The same page, whose window held the same text, at 9:00 and at 15:00; neither
    /// visit's picture shows the word. The visit at 9:00 is a moment search can lead to.
    @Test func anEarlierVisitWithTheSameWindowTextIsReached() async throws {
        let library = try await makeLibrary()
        let text = ["StaticText: The zeppelin mooring mast stands in the harbor"]
        try await visit(101, title: "Harbor", from: 9 * 60, to: 9 * 60 + 10, in: library)
        try await frame(1, of: 101, at: 9 * 60 + 1, lines: [line("Harbor history 9:01", y: 0.1)], in: library)
        try await windowText(text, from: 9 * 60, to: 9 * 60 + 10, in: library)
        try await visit(201, title: "Harbor", from: 15 * 60, to: 15 * 60 + 10, in: library)
        try await frame(2, of: 201, at: 15 * 60 + 1, lines: [line("Harbor history 15:01", y: 0.1)], in: library)
        try await windowText(text, from: 15 * 60, to: 15 * 60 + 10, in: library)

        let results = try await library.search(SearchQuery(text: "zeppelin"))
        #expect(framesReached(by: results).contains(2))
        // Open decision: whether each visit of a page with the same text is a moment of its
        // own. A reading now leads only to its latest visit, so the visit at 9:00 is left out.
        withKnownIssue("A reading leads only to its latest visit") {
            #expect(framesReached(by: results).contains(1), "The visit at 9:00 is not reached: \(results.map { ($0.frame?.id, $0.others.map(\.frame?.id)) })")
        }
        try await library.close()
    }

    // MARK: - A search on a window's text, shown at a picture of the visit

    /// The text a page's window held: a section on mooring, and the references, which the
    /// window's text keeps as two passages, as a page longer than a screen is kept.
    private let encyclopediaText = [
        "StaticText: History",
        "StaticText: The first rigid airships flew at the start of the century, and by the twenties they crossed oceans with mail and passengers on regular routes.",
        "StaticText: Their hulls were frames of light metal covered with fabric, and gas cells inside the frame gave them their lift.",
        "StaticText: Mooring",
        "StaticText: A mooring mast holds an airship by its nose so that it can turn with the wind while it is loaded. Zeppelin crews called it the high mast.",
        "StaticText: Ground handlers of hundreds of people walked the ship to the mast and held its lines until the nose cone was locked in place.",
        "StaticText: References",
        "StaticText: 1. Smith, J. (1931). Masts and sheds. London: Aero Press.",
        "StaticText: 2. Brown, K. (1929). Rigid airships. New York: Hall.",
    ]

    /// The visit of the page from 0 to 10 minutes, whose window held `encyclopediaText`, with
    /// a picture at one minute and another at six. Gives the entry of the passage on mooring.
    private func recordEncyclopedia(first: [FrameContent.Line], last: [FrameContent.Line], in library: Library) async throws -> Int64 {
        let passages = TextPassages.split(encyclopediaText)
        try #require(passages.count == 2 && passages[0].contains("Zeppelin crews") && passages[1].hasPrefix("StaticText: References"))
        try await visit(101, title: "Airship - Encyclopedia", from: 0, to: 10, in: library)
        try await frame(1, of: 101, at: 1, lines: first, in: library)
        try await frame(2, of: 101, at: 6, lines: last, in: library)
        try await windowText(encyclopediaText, from: 0, to: 10, in: library)
        return try #require(try await library.search(SearchQuery(text: "zeppelin crews")).first?.entryID)
    }

    /// The lines of the page's picture where it shows the section on mooring.
    private var mooringLines: [FrameContent.Line] {
        [
            line("Airship - Encyclopedia", y: 0.05),
            line("Mooring", y: 0.1, width: 0.15),
            line("A mooring mast holds an airship by its nose so that", y: 0.15, width: 0.6),
            line("it can turn with the wind while it is loaded.", y: 0.2, width: 0.5),
            line("Ground handlers of hundreds of people walked the ship", y: 0.25, width: 0.6),
            line("to the mast and held its lines until the nose cone was", y: 0.3, width: 0.6),
        ]
    }

    /// The lines of the page's picture where it shows the references.
    private var referenceLines: [FrameContent.Line] {
        [
            line("Airship - Encyclopedia", y: 0.05),
            line("References", y: 0.1, width: 0.15),
            line("1. Smith, J. (1931). Masts and sheds. London: Aero Press.", y: 0.15, width: 0.6),
            line("2. Brown, K. (1929). Rigid airships. New York: Hall.", y: 0.2, width: 0.5),
        ]
    }

    /// A search found by meaning, the closure giving the entry `entryID`.
    private func described(_ entryID: Int64, in library: Library) async throws -> SearchResult? {
        let found = try await library.search(SearchQuery(text: "how blimps were tied up"), related: { @concurrent _, _ in
            [RelatedEntry(entryID: entryID, score: 0.8)]
        })
        return found.first { $0.entryID == entryID }
    }

    /// The first picture of the visit shows the section that a described search matches, and
    /// the last shows the references at the page's end. The result shows the section.
    @Test func aDescribedMatchInWindowTextIsShownWhereThePageShowsIt() async throws {
        let library = try await makeLibrary()
        let mooring = try await recordEncyclopedia(first: mooringLines, last: referenceLines, in: library)
        let result = try #require(try await described(mooring, in: library))
        #expect(result.frame?.id == 1, "The described match is shown at frame \(String(describing: result.frame?.id)), the references")
        try await library.close()
    }

    /// The words of the readings a described search placed its result by are kept between
    /// searches, and let go when the readings are deleted.
    @Test func theWordsOfDeletedReadingsAreNotKept() async throws {
        let library = try await makeLibrary()
        let mooring = try await recordEncyclopedia(first: mooringLines, last: referenceLines, in: library)
        _ = try #require(try await described(mooring, in: library))
        #expect(await library.holdsReadingWords())
        let deletion = await library.deleteRecordings(ofApps: ["com.example.browser"])
        #expect(deletion.isComplete)
        #expect(await !library.holdsReadingWords())
        try await library.close()
    }

    /// No picture of the visit shows a word of the section a described search matches: the
    /// result is shown at the visit's last picture.
    @Test func aDescribedMatchNoPictureShowsStaysAtTheVisitsLastPicture() async throws {
        let library = try await makeLibrary()
        let mooring = try await recordEncyclopedia(
            first: [line("Rain expected tonight", y: 0.1, width: 0.5)],
            last: [line("Train times, Cardington", y: 0.1, width: 0.5)],
            in: library
        )
        let result = try #require(try await described(mooring, in: library))
        #expect(result.frame?.id == 2, "The described match is shown at frame \(String(describing: result.frame?.id))")
        try await library.close()
    }

    /// A search by words is shown at the latest picture of the visit that holds every word,
    /// though another picture shows more of the passage.
    @Test func aWordMatchInWindowTextIsShownWhereEveryWordIs() async throws {
        let library = try await makeLibrary()
        _ = try await recordEncyclopedia(
            first: [
                line("Airship - Encyclopedia", y: 0.05),
                line("it can turn with the wind while it is loaded.", y: 0.1, width: 0.5),
                line("Zeppelin crews called it the high mast.", y: 0.15, width: 0.5),
            ],
            last: mooringLines,
            in: library
        )
        let results = try await library.search(SearchQuery(text: "zeppelin high mast"))
        #expect(framesReached(by: results) == [1], "Frames reached: \(framesReached(by: results))")
        #expect(results.first?.matches.isEmpty == false, "The words are not marked in the picture shown")
        try await library.close()
    }

    // MARK: - Copies of one page among the first results

    /// One page seen in twelve visits an hour apart, its text a little different at each
    /// (a count of views), and eleven other pages. The marked lines have the same size, so
    /// the copies of the page are grouped by the size of their match.
    @Test func copiesOfAPageFoundByTheirWordsAreGrouped() async throws {
        let library = try await makeLibrary()
        try await recordCopiesAndOthers(in: library)
        let results = try await library.search(SearchQuery(text: "mooring mast"))
        let copies = results.prefix(10).count { $0.frame?.windowTitle == "Airship guide" }
        #expect(copies <= 1, "Copies of the page among the first ten: \(copies)")
        try await library.close()
    }

    /// The same visits, found by meaning: no line is marked, and visits more than five
    /// minutes apart are not grouped. The copies of the page fill the first ten and the
    /// reranking model's entries.
    @Test func copiesOfAPageFoundByMeaningAreGrouped() async throws {
        let library = try await makeLibrary()
        let (copyEntries, otherEntries) = try await recordCopiesAndOthers(in: library)
        let related = copyEntries.enumerated().map { RelatedEntry(entryID: $1, score: 0.9 - Float($0) * 0.001) }
            + otherEntries.enumerated().map { RelatedEntry(entryID: $1, score: 0.5 - Float($0) * 0.001) }
        let results = try await library.search(SearchQuery(text: "where blimps were tied"), related: { @concurrent _, _ in related })
        let copies = results.prefix(10).count { $0.frame?.windowTitle == "Airship guide" }
        let judged = RerankedOrder.judgedEntries(of: results)
        let judgedCopies = judged.count { copyEntries.contains($0) }
        // Open decision: how copies of one page found by meaning are grouped. Moments are
        // grouped only within five minutes, so the visits an hour apart fill the first ten.
        withKnownIssue("Copies of a page found by meaning are not grouped") {
            #expect(copies <= 1, "Copies of the page among the first ten: \(copies); entries judged: \(judged.count), of them copies of the page: \(judgedCopies)")
        }
        try await library.close()
    }

    /// Twelve visits of one page an hour apart, each with the line "The mooring mast …" at
    /// the same size, and eleven other pages with the line at sizes of their own. Gives the entries of the copies' line and of
    /// the other pages' line.
    @discardableResult
    private func recordCopiesAndOthers(in library: Library) async throws -> (copies: [Int64], others: [Int64]) {
        var id: Int64 = 1
        for visitNumber in 0..<12 {
            let minutes = Double(visitNumber) * 60
            try await visit(100 + id, title: "Airship guide", from: minutes, to: minutes + 5, in: library)
            try await frame(id, of: 100 + id, at: minutes + 1, lines: [
                line("The mooring mast of the airship guide, viewed \(visitNumber + 2) times", y: 0.1, width: 0.6),
            ], in: library)
            id += 1
        }
        for page in 0..<11 {
            let minutes = Double(page) * 60 + 30
            try await visit(100 + id, title: "Harbor page \(page)", app: "com.example.reader", from: minutes, to: minutes + 5, in: library)
            try await frame(id, of: 100 + id, at: minutes + 1, lines: [
                line("The mooring mast at harbor number \(page + 1) of the coast", y: 0.4 + CGFloat(page) * 0.01, width: 0.45 + CGFloat(page) * 0.012),
            ], in: library)
            id += 1
        }
        let found = try await library.search(SearchQuery(text: "mooring mast"))
        let all = found.flatMap { [$0] + $0.others }
        let copies = all.filter { $0.frame?.windowTitle == "Airship guide" }.compactMap(\.entryID)
        let others = all.filter { $0.frame?.windowTitle != "Airship guide" }.compactMap(\.entryID)
        return (Array(Set(copies)).sorted(), Array(Set(others)).sorted())
    }
}
