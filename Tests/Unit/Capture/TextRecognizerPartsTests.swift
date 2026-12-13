import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import App

/// What of a frame read after another is read (what changed, grown to whole lines, or the whole frame), and how what is read is taken.
struct TextRecognizerPartsTests {
    @Test func languageDiscoveryKeepsOnlyASuccessfulResult() throws {
        struct Offline: Error {}
        let wanted = TextRecognizer.firstLanguages
        var languages = TextRecognizer.SupportedLanguages()
        #expect(throws: Offline.self) { try languages.identifiers(for: wanted) { throw Offline() } }
        #expect(throws: CocoaError.self) { try languages.identifiers(for: wanted) { [] } }
        #expect(throws: CocoaError.self) { try languages.identifiers(for: wanted) { ["en-US"] } }
        #expect(try languages.identifiers(for: wanted) { ["zh-Hans", "en-US"] } == ["zh-Hans", "en-US"])
        #expect(try languages.identifiers(for: wanted) { throw Offline() } == ["zh-Hans", "en-US"])
    }

    private let width = 2560, height = 1440

    /// A white frame with black rectangles.
    private func frame(_ blocks: [CGRect]) -> CVPixelBuffer {
        let buffer = TestPixels.buffer(width: width, height: height, format: kCVPixelFormatType_32BGRA, value: 255)
        let rowBytes = TestPixels.layout(of: buffer).bytesPerRow
        TestPixels.withBytes(of: buffer) { bytes in
            for block in blocks {
                for y in Int(block.minY)..<Int(block.maxY) {
                    for x in Int(block.minX)..<Int(block.maxX) { for byte in 0..<3 { bytes[y * rowBytes + x * 4 + byte] = 0 } }
                }
            }
        }
        return buffer
    }

    private func line(_ text: String, _ box: CGRect) -> FrameContent.Line {
        FrameContent.Line(text: text, box: CGRect(x: box.minX / Double(width), y: box.minY / Double(height), width: box.width / Double(width), height: box.height / Double(height)))
    }

    private func plan(after earlier: [CGRect], lines: [FrameContent.Line] = [], now: [CGRect]) -> TextRecognizer.Plan {
        TextRecognizer.plan(of: frame(now), after: TextRecognizer.Record(pixels: frame(earlier), lines: lines), noise: 0)
    }

    /// Two words of a new line, in cells of their own, are one part, so that one reading takes the whole line.
    @Test func theWordsOfANewLineAreOnePart() throws {
        let words = [CGRect(x: 96, y: 100, width: 32, height: 20), CGRect(x: 140, y: 101, width: 40, height: 20)]
        let found = plan(after: [], now: words)
        #expect(!found.isWhole)
        #expect(found.parts.count == 1)
        let core = try #require(found.parts.first?.core)
        #expect(words.allSatisfy { core.contains($0) })
    }

    /// A change in one column of a page does not read the column beside it, and a line it cuts is read whole.
    @Test func aChangeIsReadWithTheLinesItCutsAndNoMore() throws {
        let cut = CGRect(x: 100, y: 300, width: 600, height: 20), beside = CGRect(x: 1400, y: 300, width: 600, height: 20)
        let lines = [line("cut", cut), line("beside", beside)]
        let found = plan(after: [cut, beside], lines: lines, now: [cut, beside, CGRect(x: 300, y: 306, width: 30, height: 30)])
        #expect(found.parts.count == 1)
        let part = try #require(found.parts.first)
        #expect(part.core.contains(cut))
        #expect(!part.region.intersects(beside))
        #expect(found.kept.map(\.text) == ["beside"])
        // The region is on even pixels within the frame, read in one tile.
        #expect(part.region == part.region.evenPixels)
        #expect(part.tiles.tiles.count == 1)
    }

    /// Changes far apart are parts of their own, and the frame is not read whole for them.
    @Test func changesFarApartArePartsOfTheirOwn() throws {
        let found = plan(after: [], now: [CGRect(x: 100, y: 100, width: 50, height: 20), CGRect(x: 2000, y: 1200, width: 50, height: 20)])
        #expect(found.parts.count == 2)
    }

    /// A frame that changed nearly everywhere is read whole.
    @Test func aFrameChangedEverywhereIsReadWhole() throws {
        let rows = stride(from: 40, to: height - 40, by: 60).map { CGRect(x: 40, y: $0, width: width - 80, height: 24) }
        #expect(plan(after: [], lines: rows.map { line("row", $0) }, now: rows.map { $0.offsetBy(dx: 7, dy: 0) }).isWhole)
    }

    /// A line across two cores is held by both together, and taken once.
    @Test func aLineAcrossTwoCoresIsTakenOnce() {
        let cores = [CGRect(x: 96, y: 96, width: 24, height: 512), CGRect(x: 136, y: 320, width: 24, height: 16)].map { line("", $0).box }
        let read = line("across", CGRect(x: 96, y: 320, width: 64, height: 16))
        let lines = TextRecognizer.lines(kept: [], cores: cores, read: [[read], [read]], size: CGSize(width: width, height: height))
        #expect(lines.map(\.text) == ["across"])
    }

    /// New text read as one line with the kept lines beside it replaces them, and is not lost or doubled.
    @Test func aLineReadWithKeptLinesBesideItReplacesThem() {
        let a = line("A", CGRect(x: 96, y: 100, width: 40, height: 16)), b = line("B", CGRect(x: 152, y: 100, width: 24, height: 16))
        let core = line("", CGRect(x: 192, y: 100, width: 8, height: 16)).box
        let read = line("A B C", CGRect(x: 96, y: 100, width: 104, height: 16))
        let lines = TextRecognizer.lines(kept: [a, b], cores: [core], read: [[read]], size: CGSize(width: width, height: height))
        #expect(lines.map(\.text) == ["A B C"])
        // The same with a wider C: still one line, A not doubled.
        let wide = TextRecognizer.lines(
            kept: [a, b], cores: [line("", CGRect(x: 192, y: 100, width: 24, height: 16)).box],
            read: [[line("A B C", CGRect(x: 96, y: 100, width: 120, height: 16))]], size: CGSize(width: width, height: height)
        )
        #expect(wide.map(\.text) == ["A B C"])
    }

    /// A kept line read again at a part's edge is left as it was.
    @Test func aKeptLineReadAgainAtAnEdgeIsKept() {
        let kept = line("kept", CGRect(x: 100, y: 100, width: 200, height: 16))
        let lines = TextRecognizer.lines(
            kept: [kept], cores: [line("", CGRect(x: 100, y: 140, width: 200, height: 16)).box],
            read: [[line("kept", CGRect(x: 101, y: 100, width: 200, height: 16)), line("new", CGRect(x: 100, y: 140, width: 200, height: 16))]],
            size: CGSize(width: width, height: height)
        )
        #expect(lines.map(\.text).sorted() == ["kept", "new"])
    }

    /// The margin can give a single reading of two unchanged lines on opposite sides of a window edge.
    @Test func linesReadTogetherOnlyInTheMarginKeepTheirPlaces() throws {
        let a = CGRect(x: 208, y: 152, width: 36, height: 16), b = CGRect(x: 260, y: 152, width: 36, height: 16)
        let kept = [line("A", a), line("B", b)]
        let change = CGRect(x: 184, y: 124, width: 136, height: 20)
        let found = plan(after: [a, b], lines: kept, now: [a, b, change])
        let part = try #require(found.parts.first)
        let together = a.union(b)
        #expect(found.parts.count == 1 && found.kept == kept)
        #expect(part.region.contains(together) && !part.core.intersects(together))
        let new = line("new", change)
        let lines = TextRecognizer.lines(
            kept: found.kept, cores: [line("", part.core).box], read: [[new, line("A B", together)]],
            size: CGSize(width: width, height: height)
        )
        #expect(lines == kept + [new])
        let window = CGRect(x: 0, y: 0, width: 250 / Double(width), height: 1)
        #expect(FrameContent(lines: lines).partitioned(byFrontWindow: window).frontText == "A")
    }

    /// Scaling the top and height separately puts the bottom of this core just past the next line.
    @Test func touchingACoreIsNotOverlappingIt() {
        let core = line("", CGRect(x: 180, y: 300, width: 120, height: 50)).box
        let a = line("A", CGRect(x: 200, y: 350, width: 40, height: 16))
        let b = line("B", CGRect(x: 251, y: 350, width: 40, height: 16))
        let joined = line("A B", CGRect(x: 200, y: 350, width: 91, height: 16))
        let lines = TextRecognizer.lines(kept: [a, b], cores: [core], read: [[joined]], size: CGSize(width: width, height: height))
        #expect(lines == [a, b])
    }

    /// Even a full stop at the bottom of the line can join earlier text to the change.
    @Test func aLineExtendingIntoANarrowChangeReplacesItsPieces() {
        let a = line("A", CGRect(x: 208, y: 152, width: 36, height: 16))
        let b = line("B", CGRect(x: 260, y: 152, width: 36, height: 16))
        let core = line("", CGRect(x: 304, y: 166, width: 2, height: 2)).box
        let updated = line("A B.", CGRect(x: 208, y: 152, width: 98, height: 16))
        let lines = TextRecognizer.lines(kept: [a, b], cores: [core], read: [[updated]], size: CGSize(width: width, height: height))
        #expect(lines == [updated])
    }

    @Test func anUnchangedFrameHasNoParts() throws {
        let block = CGRect(x: 100, y: 100, width: 300, height: 20)
        let found = plan(after: [block], lines: [line("same", block)], now: [block])
        #expect(found.parts.isEmpty)
        #expect(found.kept.map(\.text) == ["same"])
    }
}
