import CoreGraphics
import Foundation
import Testing
@testable import App

struct SearchRankingTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func line(_ text: String, x: CGFloat = 0.1, y: CGFloat, width: CGFloat = 0.2) -> FrameContent.Line {
        FrameContent.Line(text: text, box: CGRect(x: x, y: y, width: width, height: 0.02))
    }

    /// A library with one sealed chunk, ready for frames.
    private func makeLibrary() async throws -> (Library, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "SearchRankingTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        return (library, directory)
    }

    /// Records one frame with its own segment and content, `minutes` after the start.
    private func record(
        _ id: Int64, in library: Library, minutes: Double, app: String = "a", title: String?, content: FrameContent
    ) async throws {
        let date = start.addingTimeInterval(minutes * 60)
        try await library.insert(SegmentRecord(
            id: id, bundleID: app, appName: app, windowTitle: title, url: nil, displayID: 1, startDate: date, endDate: date
        ))
        let frame = FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), segmentID: id)
        try await library.insert(frame, extendingSegmentTo: date)
        try await library.setContent(id: id, inserting: (content, title), forFrame: id)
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

    @Test func titleOutranksFrontTextWhichOutranksOtherText() async throws {
        let (library, directory) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let filler = "lorem ipsum dolor sit amet"
        // Oldest first, so recency would give the opposite order. Sizes differ so that no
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
        #expect(results.map(\.id) == [1, 2, 3])
        // A match in the title alone has no line to point at.
        #expect(results[0].matches.isEmpty)
        #expect(results[1].matches.count == 1)
    }

    @Test func lookAlikesAreDroppedFromTextResultsOnly() async throws {
        let (library, directory) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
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
        #expect(Set(results.map(\.id)).contains(4))

        // Starred moments are all results, whatever they look like.
        for minutes in [0.0, 4, 60, 120] { try await library.addStar(at: start.addingTimeInterval(minutes * 60 + 1)) }
        #expect(try await library.search(SearchQuery(isStarredOnly: true)).count == 4)
    }

    /// A star marks a time. Its result is that time, showing the frame on screen then.
    @Test func aStarIsAMomentShownByTheFrameOfItsTime() async throws {
        let (library, folder) = try await makeLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await record(1, in: library, minutes: 1, title: "One", content: FrameContent(lines: [line("first", y: 0.1, width: 0.2)]))
        try await record(2, in: library, minutes: 2, title: "Two", content: FrameContent(lines: [line("second", y: 0.1, width: 0.2)]))
        let moment = start.addingTimeInterval(90)
        try await library.addStar(at: moment)
        #expect(try await library.starDates(from: start, to: start.addingTimeInterval(600)) == [moment])

        let results = try await library.search(SearchQuery(isStarredOnly: true))
        #expect(results.map(\.date) == [moment])
        #expect(results.first?.frame.id == 1)
        // Together with text, only stars whose frame matches.
        #expect(try await library.search(SearchQuery(text: "first", isStarredOnly: true)).count == 1)
        #expect(try await library.search(SearchQuery(text: "second", isStarredOnly: true)).isEmpty)

        try await library.removeStars(from: moment.addingTimeInterval(-1), to: moment.addingTimeInterval(1))
        #expect(try await library.search(SearchQuery(isStarredOnly: true)).isEmpty)
    }
}
