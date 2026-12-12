import AppKit
import CoreText
import Foundation
import Testing
@testable import App

/// Vision's reading of captured frames. The other tests of text use `TestReader`.
///
/// Vision's models are the Mac's own, and while other work keeps the Neural Engine busy they
/// fail at times or take many seconds, so these tests run only when asked for. The app then
/// leaves the frame unfinished and reads it again later, and these tests do the same, every
/// 5 s for up to a minute, saying why each try failed.
@Suite(.temporaryFolder, .liveSystem) struct TextRecognizerTests {
    private let recognizer = TextRecognizer()

    /// Runs `body` until it does not throw, for up to a minute.
    private func retrying<T>(_ body: () async throws -> T) async throws -> T? {
        var failures: [String] = []
        for _ in 0..<12 {
            do {
                return try await body()
            } catch {
                failures.append(error.localizedDescription)
                try await Task.sleep(for: .seconds(5))
            }
        }
        Issue.record("Vision did not read the frame: \(failures)")
        return nil
    }

    @Test(.timeLimit(.minutes(2))) func visionReadsTheLinesOfAFrame() async throws {
        let lines = ["Quarterly budget review", "Flight confirmation ZX81"]
        let buffer = TestImages.pixelBuffer(lines: lines)
        let drawn = try #require(TestImages.lines(of: buffer))
        guard let read = try await retrying({
            try await recognizer.prepare()
            return try await recognizer.read(buffer, after: nil, noise: 0).content.lines
        }) else { return }
        #expect(read.map(\.text) == lines)
        for (line, place) in zip(read, drawn) {
            #expect(line.box.intersects(place.box), "\(line.text): read at \(line.box), drawn at \(place.box)")
        }
    }

    /// A line of text drawn on a screen, in points of a display of two pixels a point.
    private struct ScreenLine {
        let text: String
        let language: String
        let x: CGFloat
        let y: CGFloat
        var size: CGFloat = 15
        /// Whether the characters outside Latin script are bold, as a chat app sets a phrase.
        var boldsOtherScripts = false
    }

    /// A frame of a 5K display, 5,120 by 2,880 pixels, light text on a dark ground, with the
    /// lines drawn by Core Text in the system font for their language.
    private func darkFrame(_ lines: [ScreenLine]) -> CVReadOnlyPixelBuffer {
        TestImages.pixelBuffer(width: 5120, height: 2880) { context in
            context.setFillColor(CGColor(gray: 0.12, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 5120, height: 2880))
            context.scaleBy(x: 2, y: 2)
            for line in lines {
                let font = CTFontCreateUIFontForLanguage(.system, line.size, line.language as CFString)!
                let bold = CTFontCreateUIFontForLanguage(.emphasizedSystem, line.size, line.language as CFString)!
                let text = NSMutableAttributedString(string: line.text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 0.85),
                    NSAttributedString.Key(kCTLanguageAttributeName as String): line.language,
                ])
                if line.boldsOtherScripts {
                    for (offset, unit) in line.text.utf16.enumerated() where unit > 0x2FF && !(0x2000...0x206F).contains(unit) {
                        text.addAttribute(NSAttributedString.Key(kCTFontAttributeName as String), value: bold, range: NSRange(location: offset, length: 1))
                    }
                }
                context.textPosition = CGPoint(x: line.x, y: 1440 - line.y)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
        }
    }

    /// The letters and digits of a text, with full-width forms folded, as the word index
    /// reads it: spaces and punctuation, which Vision reads in more than one form, left out.
    private func folded(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.filter { $0.isLetter || $0.isNumber }
    }

    /// Every script is read on a 5K frame, whatever languages the user has set: a line
    /// of English that holds a bold Chinese phrase in quotes, and a line longer than a tile,
    /// which no tile reads whole and two tiles read in parts.
    @Test(.timeLimit(.minutes(3))) func visionReadsEveryScriptOfAScreen() async throws {
        let lines = [
            ScreenLine(text: "Searched for the meeting notes from last Tuesday", language: "en", x: 40, y: 40),
            ScreenLine(text: "下周一上午十点开会讨论 Vision 预算", language: "zh-Hans", x: 40, y: 80),
            ScreenLine(text: "• re: “冰镇馒头” is recognized as gibberish", language: "en", x: 40, y: 120, size: 24, boldsOtherScripts: true),
            ScreenLine(text: "會議改到下週三下午兩點", language: "zh-Hant", x: 40, y: 170),
            ScreenLine(text: "明日の会議は午後三時からです", language: "ja", x: 40, y: 200),
            ScreenLine(text: "Встреча перенесена на четверг", language: "ru", x: 40, y: 280),
            ScreenLine(text: "การประชุมเลื่อนไปวันพฤหัสบดี", language: "th", x: 40, y: 320),
            ScreenLine(
                text: "The quarterly report is due on Friday and every team has to send its numbers before noon",
                language: "en", x: 1000, y: 400, size: 24
            ),
        ]
        let frame = darkFrame(lines)
        guard let read = try await retrying({
            try await recognizer.prepare()
            return try await recognizer.read(frame, after: nil, noise: 0).content.lines
        }) else { return }
        for line in lines {
            #expect(read.contains { folded($0.text) == folded(line.text) }, "\(line.text) was not read; read: \(read.map(\.text))")
        }
        // The long line is one line, where it was drawn.
        let crossing = try #require(read.first { $0.text.hasPrefix("The quarterly report") })
        #expect(crossing.box.minX < 0.45 && crossing.box.maxX > 0.55)
    }

    /// Lines of Korean are read, also a lone one that Vision, with Chinese first, reads as
    /// Chinese characters (found on a 5K page with nothing else on it), and Arabic.
    @Test(.timeLimit(.minutes(3))) func visionReadsKoreanAndArabic() async throws {
        let lines = [
            ScreenLine(text: "오늘 오후 세 시에 회의실에서 회의가 있습니다.", language: "ko", x: 300, y: 200, size: 11),
            ScreenLine(text: "내일 회의는 오후 세 시에 시작합니다", language: "ko", x: 1800, y: 1100),
            ScreenLine(text: "عفوًا، أين تقع أقرب محطة قطار؟", language: "ar", x: 1800, y: 1200),
        ]
        let frame = darkFrame(lines)
        guard let read = try await retrying({
            try await recognizer.prepare()
            return try await recognizer.read(frame, after: nil, noise: 0).content.lines
        }) else { return }
        for line in lines {
            #expect(read.contains { folded($0.text) == folded(line.text) }, "\(line.text) was not read; read: \(read.map(\.text))")
        }
    }

    /// A frame read after another of the same display is read as a whole: the tiles that did
    /// not change keep their lines, a line added in one tile is read, and the lines are those
    /// of the frame read alone.
    @Test(.timeLimit(.minutes(3))) func aFrameReadAfterAnotherIsReadWhole() async throws {
        let kept = ScreenLine(text: "Searched for the meeting notes from last Tuesday", language: "en", x: 40, y: 40)
        let added = ScreenLine(text: "Flight confirmation ZX81 leaves at noon", language: "en", x: 1900, y: 1200)
        let before = darkFrame([kept]), after = darkFrame([kept, added])
        guard let (alone, following) = try await retrying({
            try await recognizer.prepare()
            let earlier = try await recognizer.read(before, after: nil, noise: 0)
            return (try await recognizer.read(after, after: nil, noise: 0), try await recognizer.read(after, after: earlier, noise: 0))
        }) else { return }
        #expect(following.content == alone.content)
        #expect(following.content.lines.map { folded($0.text) }.sorted() == [folded(kept.text), folded(added.text)].sorted())
    }

    /// A tile of one color is not read and holds no line: a frame whose only line is gone,
    /// read after the frame that showed it, has none, in any tile, and the line is read
    /// again when it is back.
    @Test(.timeLimit(.minutes(3))) func aFrameOfOneColorLosesTheLinesOfTheFrameBefore() async throws {
        let line = ScreenLine(text: "Searched for the meeting notes from last Tuesday", language: "en", x: 300, y: 200)
        let shown = darkFrame([line]), empty = darkFrame([])
        guard let (first, gone, back) = try await retrying({
            try await recognizer.prepare()
            let first = try await recognizer.read(shown, after: nil, noise: 0)
            let gone = try await recognizer.read(empty, after: first, noise: 0)
            return (first, gone, try await recognizer.read(shown, after: gone, noise: 0))
        }) else { return }
        #expect(first.content.lines.map { folded($0.text) } == [folded(line.text)])
        #expect(gone.content.lines.isEmpty)
        #expect((gone.record as? TextRecognizer.Record)?.readings.allSatisfy(\.isEmpty) == true)
        #expect(back.content == first.content)
    }

    /// A frame is read the same in both orders (`TextRecognizer.Order`): the lines, their boxes
    /// and where lines that cross tiles are joined.
    @Test(.timeLimit(.minutes(3))) func aFrameIsReadTheSameInBothOrders() async throws {
        let frame = darkFrame([
            ScreenLine(text: "Searched for the meeting notes from last Tuesday", language: "en", x: 40, y: 40),
            ScreenLine(text: "下周一上午十点开会讨论 Vision 预算", language: "zh-Hans", x: 40, y: 80),
            ScreenLine(text: "• re: “冰镇馒头” is recognized as gibberish", language: "en", x: 40, y: 120, size: 24, boldsOtherScripts: true),
            ScreenLine(text: "明日の会議は午後三時からです", language: "ja", x: 1300, y: 200),
            ScreenLine(text: "Встреча перенесена на четверг", language: "ru", x: 40, y: 760),
            ScreenLine(text: "내일 회의는 오후 세 시에 시작합니다", language: "ko", x: 1800, y: 1100),
            ScreenLine(text: "عفوًا، أين تقع أقرب محطة قطار؟", language: "ar", x: 1800, y: 1200),
            ScreenLine(
                text: "The quarterly report is due on Friday and every team has to send its numbers before noon",
                language: "en", x: 1000, y: 400, size: 24
            ),
            ScreenLine(text: "~/Developer/App/Sources/Capture/TextRecognizer.swift:218", language: "en", x: 1150, y: 700, size: 11),
        ])
        guard let (oneAfterAnother, atOnce) = try await retrying({
            try await recognizer.prepare()
            return (
                try await TextRecognizer.read(frame, with: TextRecognizer.passes, after: nil, noise: 0, order: .oneAfterAnother).content,
                try await TextRecognizer.read(frame, with: TextRecognizer.passes, after: nil, noise: 0, order: .atOnce).content
            )
        }) else { return }
        #expect(oneAfterAnother.lines.count >= 9)
        #expect(oneAfterAnother == atOnce)
    }

    /// Chinese read from a frame is found by a search for a word of it, which the word index
    /// splits into pairs of characters.
    @Test(.timeLimit(.minutes(3))) func chineseReadFromAFrameIsFoundBySearch() async throws {
        let directory = TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        // The reading has as long as Vision takes: the clock that would end it never moves.
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: recognizer)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.chat", appName: "Chat", title: "Notes", at: date)
        }
        let frame = darkFrame([ScreenLine(text: "• re: “冰镇馒头” is recognized as gibberish", language: "en", x: 40, y: 40, size: 24, boldsOtherScripts: true)])
        // The frame is read when it is captured, or, if Vision failed then, later from its chunk.
        pipeline.submit(CaptureSample(pixelBuffer: frame, displayID: 1, date: Date()))
        await pipeline.seal()
        await indexer.drain()
        _ = try await retrying {
            guard await indexer.readWaitingFrames() else { throw RecognitionPending() }
        }
        let results = try await library.search(SearchQuery(text: "馒头"))
        #expect(results.count == 1)
        #expect(try await library.search(SearchQuery(text: "冰镇馒头")).count == 1)
    }

    private struct RecognitionPending: LocalizedError {
        var errorDescription: String? { "the frame is still to be read" }
    }
}
