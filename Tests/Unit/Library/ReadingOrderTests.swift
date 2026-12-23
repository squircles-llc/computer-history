import CoreGraphics
import Testing
@testable import App

/// The order in which the lines of a picture are told.
struct ReadingOrderTests {
    private func line(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat) -> CGRect { CGRect(x: x, y: y, width: width, height: 16) }

    /// The columns of an article have lines at heights of their own.
    private var article: [CGRect] {
        [line(10, 4, 300), line(1200, 4, 100)] + (0..<6).map { line(40, 60 + CGFloat($0) * 22, 700) }
            + (0..<5).map { line(800, 66 + CGFloat($0) * 25, 300) }
    }

    @Test func columnsAreReadOneAfterAnother() {
        let shuffled = article.indices.sorted { (article[$0].minY, article[$0].minX) < (article[$1].minY, article[$1].minX) }
        let order = ReadingOrder.order(of: shuffled.map { article[$0] })
        #expect(order.map { shuffled[$0] } == Array(article.indices))
    }

    @Test func theRowsOfATableStayTogether() {
        let table = (0..<5).flatMap { [line(40, CGFloat($0) * 30, 120), line(400, CGFloat($0) * 30 + 1, 60), line(700, CGFloat($0) * 30, 60)] }
        #expect(ReadingOrder.order(of: table) == Array(table.indices))
    }

    @Test func rightToLeftPagesBeginAtTheRight() {
        let mirrored = article.map { CGRect(x: 1400 - $0.maxX, y: $0.minY, width: $0.width, height: $0.height) }
        #expect(ReadingOrder.order(of: mirrored, isRightToLeft: true) == Array(article.indices))
        #expect(ReadingOrder.isRightToLeft(["قناة السويس", "Suez"]))
        #expect(!ReadingOrder.isRightToLeft(["Suez Canal", "قناة", "1869"]))
    }

    @Test func everyLineIsKeptOnce() {
        var generator = SystemRandomNumberGenerator()
        for count in [0, 1, 2, 60] {
            let boxes = (0..<count).map { _ in
                CGRect(x: .random(in: 0...900, using: &generator), y: .random(in: 0...900, using: &generator), width: .random(in: 0...400, using: &generator), height: .random(in: 0...40, using: &generator))
            }
            #expect(ReadingOrder.order(of: boxes).sorted() == Array(boxes.indices))
        }
    }

    /// Text recognition can give a line a box with no height or no width.
    @Test func linesThatTakeNoRoomAreKept() {
        let flat = [0, 200].flatMap { x in [10, 60].map { y in CGRect(x: x, y: y, width: 50, height: 0) } }
        #expect(ReadingOrder.order(of: flat) == [0, 2, 1, 3])
        for boxes in [flat, flat.map { CGRect(x: $0.minX, y: $0.minY, width: 0, height: 20) }, flat.map { CGRect(origin: $0.origin, size: .zero) }] {
            #expect(ReadingOrder.order(of: boxes).sorted() == Array(boxes.indices))
            #expect(ReadingOrder.order(of: boxes, isRightToLeft: true).sorted() == Array(boxes.indices))
        }
    }

    /// The parts of the screen stay apart: a window in front is read before what is behind it.
    @Test func theWindowInFrontIsReadFirst() {
        func line(_ text: String, _ x: CGFloat, _ y: CGFloat, front: Bool) -> FrameContent.Line {
            FrameContent.Line(text: text, box: CGRect(x: x, y: y, width: 0.2, height: 0.02), isInFrontWindow: front)
        }
        let content = FrameContent(lines: [
            line("behind", 0, 0, front: false), line("one", 0.1, 0.1, front: true), line("right one", 0.6, 0.11, front: true),
            line("two", 0.1, 0.13, front: true), line("right two", 0.6, 0.15, front: true), line("three", 0.1, 0.16, front: true),
        ])
        #expect(content.inReadingOrder(size: CGSize(width: 1440, height: 900)).lines.map(\.text) == ["one", "two", "three", "right one", "right two", "behind"])
    }
}
