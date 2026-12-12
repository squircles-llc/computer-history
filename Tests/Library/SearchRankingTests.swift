import CoreGraphics
import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder)
struct SearchRankingTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func line(_ text: String, x: CGFloat = 0.1, y: CGFloat, width: CGFloat = 0.2) -> FrameContent.Line {
        FrameContent.Line(text: text, box: CGRect(x: x, y: y, width: width, height: 0.02))
    }

    /// A library with one sealed chunk, ready for frames.
    private func makeLibrary() async throws -> (Library, URL) {
        let directory = TemporaryFolder.current.appending(path: "SearchRankingTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        return (library, directory)
    }

    /// Records one frame with its own window and content, `minutes` after the start.
    private func record(
        _ id: Int64, in library: Library, minutes: Double, app: String = "a", title: String?, content: FrameContent
    ) async throws {
        let date = start.addingTimeInterval(minutes * 60)
        try await library.insert(frontWindow(
            id: id, bundleID: app, appName: app, windowTitle: title, url: nil, displayID: 1, startDate: date, endDate: date
        ))
        let frame = FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id)
        try await library.insert(frame)
        try await library.setReading(content.reading, forFrame: id)
    }

    @Test func linesMostlyInsideTheFrontWindowComeFirstAndSurviveStorage() {
        let recognized = FrameContent(lines: [
            line("behind", x: 0.05, y: 0.1), line("inside", x: 0.5, y: 0.3), line("straddling", x: 0.25, y: 0.5),
        ])
        // The window covers the right 60%; "straddling" has a quarter of its box inside.
        let content = recognized.partitioned(byFrontWindow: CGRect(x: 0.4, y: 0, width: 0.6, height: 1))
        #expect(content.frontText == "inside")
        #expect(content.otherText == "behind\nstraddling")
        let stored = FrameContent(frontText: content.frontText, otherText: content.otherText, packedBoxes: content.packedBoxes)
        #expect(stored.lines.map(\.text) == ["inside", "behind", "straddling"])
        #expect(stored.lines.map(\.isInFrontWindow) == [true, false, false])
        #expect(abs(stored.lines[0].box.minX - 0.5) < 0.001)
        #expect(recognized.partitioned(byFrontWindow: nil).frontText.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aWindowIsFoundByItsTitleBeforeLongerTextThatHoldsTheWord() async throws {
        let (library, _) = try await makeLibrary()
        let filler = "lorem ipsum dolor sit amet"
        // Oldest first, so recency would give another order. Sizes differ so that no
        // result is taken for a look-alike of another.
        try await record(1, in: library, minutes: 0, app: "a", title: "Budget", content: FrameContent(lines: [
            line(filler, y: 0.1, width: 0.5),
        ]).partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1)))
        try await record(2, in: library, minutes: 10, app: "b", title: "Notes", content: FrameContent(lines: [
            line("budget", y: 0.1, width: 0.1), line(filler, y: 0.2, width: 0.5),
        ]).partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1)))
        try await record(3, in: library, minutes: 20, app: "c", title: "Mail", content: FrameContent(lines: [
            line("budget", y: 0.1, width: 0.3), line(filler, y: 0.2, width: 0.5),
        ]).partitioned(byFrontWindow: nil))

        let results = try await library.search(SearchQuery(text: "budget"))
        // The title by itself is the shortest text that holds the word. Text behind the window
        // in front stands in no document, so its entry is shorter than the same text under a title.
        #expect(results.map(\.frame?.id) == [1, 3, 2])
        // A match in the title alone has no line to point at.
        #expect(results[0].matches.isEmpty)
        #expect(results[2].matches.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func lookAlikesAreDroppedFromTextResultsOnly() async throws {
        let (library, _) = try await makeLibrary()
        let window = CGRect(x: 0, y: 0, width: 1, height: 1)
        // The same line at another place, an hour later in another window: same size.
        try await record(1, in: library, minutes: 0, title: "One", content: FrameContent(lines: [
            line("meeting agenda", y: 0.1),
        ]).partitioned(byFrontWindow: window))
        try await record(2, in: library, minutes: 60, title: "Two", content: FrameContent(lines: [
            line("meeting agenda", y: 0.6), line("second point", y: 0.7, width: 0.4),
        ]).partitioned(byFrontWindow: window))
        // Another size, but the same window as the first within five minutes.
        try await record(3, in: library, minutes: 4, title: "One", content: FrameContent(lines: [
            line("meeting agenda for Monday", y: 0.1, width: 0.35),
        ]).partitioned(byFrontWindow: window))
        // Another size, the same window, much later: a result of its own.
        try await record(4, in: library, minutes: 120, title: "One", content: FrameContent(lines: [
            line("meeting agenda, revised and extended", y: 0.1, width: 0.5),
        ]).partitioned(byFrontWindow: window))

        let results = try await library.search(SearchQuery(text: "agenda"))
        #expect(results.count == 2)
        #expect(Set(results.map(\.frame?.id)).contains(4))

        // The moments at markers are all results, whatever they look like.
        for minutes in [0.0, 4, 60, 120] { try await library.addMarker(at: start.addingTimeInterval(minutes * 60 + 1)) }
        #expect(try await library.search(SearchQuery(isLimitedToMarked: true)).count == 4)
    }

    /// A marker belongs to a time. Its result is that time, showing the frame on screen then.
    @Test(.timeLimit(.minutes(1))) func aMarkerIsAMomentShownByTheFrameOfItsTime() async throws {
        let (library, _) = try await makeLibrary()
        try await record(1, in: library, minutes: 1, title: "One", content: FrameContent(lines: [line("first", y: 0.1, width: 0.2)]))
        try await record(2, in: library, minutes: 2, title: "Two", content: FrameContent(lines: [line("second", y: 0.1, width: 0.2)]))
        let moment = start.addingTimeInterval(90)
        try await library.addMarker(at: moment)
        #expect(try await library.markerDates(from: start, to: start.addingTimeInterval(600)) == [moment])

        let results = try await library.search(SearchQuery(isLimitedToMarked: true))
        #expect(results.map(\.date) == [moment])
        #expect(results.first?.frame?.id == 1)
        // Together with text, only markers whose frame matches.
        #expect(try await library.search(SearchQuery(text: "first", isLimitedToMarked: true)).count == 1)
        #expect(try await library.search(SearchQuery(text: "second", isLimitedToMarked: true)).isEmpty)

        #expect(try await library.toggleMarker(at: moment, within: moment.addingTimeInterval(-1)...moment.addingTimeInterval(1)) == .deleted(moment))
        #expect(try await library.search(SearchQuery(isLimitedToMarked: true)).isEmpty)
    }

    /// Each toggle answers from what the library holds, so toggles asked for one after another,
    /// before anyone reads the markers again, alternate.
    @Test(.timeLimit(.minutes(1))) func togglesOfOneMomentAlternate() async throws {
        let (library, _) = try await makeLibrary()
        let moment = start.addingTimeInterval(90)
        let range = moment.addingTimeInterval(-0.5)...moment.addingTimeInterval(0.5)
        async let first = library.toggleMarker(at: moment, within: range)
        async let second = library.toggleMarker(at: moment, within: range)
        let answers = try await [first, second]
        #expect(Set(answers) == [.added(moment), .deleted(moment)])
        #expect(try await library.markerDates(from: start, to: start.addingTimeInterval(600)).isEmpty)
        #expect(try await library.toggleMarker(at: moment, within: range) == .added(moment))
        #expect(try await library.markerDates(from: start, to: start.addingTimeInterval(600)) == [moment])
    }

    /// The stretch one tick covers grows as the timeline zooms out; a toggle there deletes one
    /// marker, the nearest, and the others stay.
    @Test(.timeLimit(.minutes(1))) func aToggleDeletesOnlyTheNearestMarker() async throws {
        let (library, _) = try await makeLibrary()
        let markers = [60.0, 100, 170].map { start.addingTimeInterval($0) }
        for marker in markers { try await library.addMarker(at: marker) }
        let range = start...start.addingTimeInterval(300)
        #expect(try await library.toggleMarker(at: start.addingTimeInterval(120), within: range) == .deleted(markers[1]))
        #expect(try await library.markerDates(from: start, to: start.addingTimeInterval(600)) == [markers[0], markers[2]])
        try await library.deleteMarker(at: markers[2])
        #expect(try await library.markerDates(from: start, to: start.addingTimeInterval(600)) == [markers[0]])
    }
}
