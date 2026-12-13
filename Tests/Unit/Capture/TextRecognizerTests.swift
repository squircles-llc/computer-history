import AppKit
import CoreText
import Foundation
import Synchronization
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
    /// The app's limit for each request.
    private let limit = TimeLimit.Bound(duration: TextIndexer.recognitionTimeLimit, clock: ContinuousClock())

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
            return try await recognizer.read(buffer, after: nil, noise: 0, limit: limit).content.lines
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
    /// With `panel`, a lighter rectangle in points with a top-left origin is drawn over the
    /// lines, with lines of its own.
    private func darkFrame(_ lines: [ScreenLine], panel: (rect: CGRect, lines: [ScreenLine])? = nil) -> CVReadOnlyPixelBuffer {
        TestImages.pixelBuffer(width: 5120, height: 2880) { context in
            context.setFillColor(CGColor(gray: 0.12, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 5120, height: 2880))
            context.scaleBy(x: 2, y: 2)
            var lines = lines
            if let panel {
                draw(lines, in: context)
                context.setFillColor(CGColor(gray: 0.22, alpha: 1))
                context.fill(CGRect(x: panel.rect.minX, y: 1440 - panel.rect.maxY, width: panel.rect.width, height: panel.rect.height))
                lines = panel.lines
            }
            draw(lines, in: context)
        }
    }

    private func draw(_ lines: [ScreenLine], in context: CGContext) {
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
            return try await recognizer.read(frame, after: nil, noise: 0, limit: limit).content.lines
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
            return try await recognizer.read(frame, after: nil, noise: 0, limit: limit).content.lines
        }) else { return }
        for line in lines {
            #expect(read.contains { folded($0.text) == folded(line.text) }, "\(line.text) was not read; read: \(read.map(\.text))")
        }
    }

    /// A frame read after another of the same display is read as a whole: the lines that did
    /// not change are kept, a line added is read, and the lines are those of the frame read alone.
    @Test(.timeLimit(.minutes(3))) func aFrameReadAfterAnotherIsReadWhole() async throws {
        let kept = ScreenLine(text: "Searched for the meeting notes from last Tuesday", language: "en", x: 40, y: 40)
        let added = ScreenLine(text: "Flight confirmation ZX81 leaves at noon", language: "en", x: 1900, y: 1200)
        let before = darkFrame([kept]), after = darkFrame([kept, added])
        guard let (alone, following) = try await retrying({
            try await recognizer.prepare()
            let earlier = try await recognizer.read(before, after: nil, noise: 0, limit: limit)
            return (try await recognizer.read(after, after: nil, noise: 0, limit: limit), try await recognizer.read(after, after: earlier, noise: 0, limit: limit))
        }) else { return }
        #expect(following.content.lines.map { folded($0.text) } == alone.content.lines.map { folded($0.text) })
        #expect(following.content.lines.map { folded($0.text) }.sorted() == [folded(kept.text), folded(added.text)].sorted())
    }

    /// A part of one color is not read and holds no line: a frame whose only line is gone,
    /// read after the frame that showed it, has none, and the line is read again when it is back.
    @Test(.timeLimit(.minutes(3))) func aFrameOfOneColorLosesTheLinesOfTheFrameBefore() async throws {
        let line = ScreenLine(text: "Searched for the meeting notes from last Tuesday", language: "en", x: 300, y: 200)
        let shown = darkFrame([line]), empty = darkFrame([])
        guard let (first, gone, back) = try await retrying({
            try await recognizer.prepare()
            let first = try await recognizer.read(shown, after: nil, noise: 0, limit: limit)
            let gone = try await recognizer.read(empty, after: first, noise: 0, limit: limit)
            return (first, gone, try await recognizer.read(shown, after: gone, noise: 0, limit: limit))
        }) else { return }
        #expect(first.content.lines.map { folded($0.text) } == [folded(line.text)])
        #expect(gone.content.lines.isEmpty)
        #expect((gone.record as? TextRecognizer.Record)?.lines.isEmpty == true)
        #expect(back.content.lines.map { folded($0.text) } == first.content.lines.map { folded($0.text) })
    }

    /// A screen as it changes, read one frame after another: each frame's lines are those a
    /// reading of the frame alone gives, each line drawn once. The steps are those
    /// of using a Mac: a line edited, a column scrolled, a panel opened over the text and
    /// closed, a word typed at the end of a line, an English line replaced by a Chinese one that holds a Latin word,
    /// and every line changed at once, which is read as a whole frame.
    @Test(.timeLimit(.minutes(5)), arguments: [TextRecognizer.Order.oneAfterAnother, .atOnce])
    func aChangingScreenIsReadAsItsFramesAlone(order: TextRecognizer.Order) async throws {
        let texts: [(String, String)] = [
            ("Searched for the meeting notes from last Tuesday", "en"), ("下周一上午十点开会讨论预算", "zh-Hans"),
            ("내일 회의는 오후 세 시에 시작합니다", "ko"), ("Встреча перенесена на четверг", "ru"),
            ("The quarterly report is due on Friday", "en"), ("明日の会議は午後三時からです", "ja"),
            ("عفوًا، أين تقع أقرب محطة قطار؟", "ar"), ("Flight confirmation ZX81 leaves at noon", "en"),
        ]
        /// The column of lines from `first` on, from `top` down, 60 points apart.
        func column(_ lines: [(String, String)], top: CGFloat, x: CGFloat = 200) -> [ScreenLine] {
            lines.enumerated().map { ScreenLine(text: $1.0, language: $1.1, x: x, y: top + CGFloat($0) * 60) }
        }
        let other = ScreenLine(text: "Sources/Capture/TextRecognizer.swift", language: "en", x: 1600, y: 900)
        let panel = CGRect(x: 150, y: 330, width: 900, height: 200)
        let panelLines = [ScreenLine(text: "Do you want to save the changes", language: "en", x: 200, y: 380), ScreenLine(text: "Your changes will be lost", language: "en", x: 200, y: 450)]
        var edited = texts
        edited[3] = ("Встреча перенесена на пятницу", "ru")
        var scrolled = edited + [("Remember to book the room", "en")]
        scrolled.removeFirst()
        var typed = scrolled
        typed[3] = ("The quarterly report is due on Friday morning", "en")
        var mixed = typed
        mixed[6] = ("下周二下午三点开会讨论 Vision 评审", "zh-Hans")
        let steps: [(lines: [ScreenLine], panel: CGRect?)] = [
            (column(texts, top: 200) + [other], nil),
            (column(edited, top: 200) + [other], nil),
            (column(scrolled, top: 200) + [other], nil),
            (column(scrolled, top: 200) + [other], panel),
            (column(scrolled, top: 200) + [other], nil),
            (column(typed, top: 200) + [other], nil),
            (column(mixed, top: 200) + [other], nil),
            (column(texts.reversed(), top: 230, x: 260) + [ScreenLine(text: "Window menu", language: "en", x: 1650, y: 960)], nil),
        ]
        var earlier: TextRecognizer.Record?
        for (index, step) in steps.enumerated() {
            let visible = step.lines.filter { line in step.panel.map { !$0.intersects(CGRect(x: line.x, y: line.y - 20, width: 10, height: 30)) } ?? true }
                + (step.panel == nil ? [] : panelLines)
            let frame = darkFrame(step.lines, panel: step.panel.map { ($0, panelLines) })
            let checks = Mutex(0)
            let deadline = limit
            let checkpoint: TextReader.Checkpoint = {
                #expect(!deadline.hasWorkInFlight())
                checks.withLock { $0 += 1 }
            }
            guard let (read, alone) = try await retrying({
                try await recognizer.prepare()
                return (
                    try await TextRecognizer.read(frame, with: TextRecognizer.passes, after: earlier, noise: 0, order: order, limit: limit, checkpoint: checkpoint),
                    try await TextRecognizer.read(frame, with: TextRecognizer.passes, after: nil, noise: 0, order: order, limit: limit)
                )
            }) else { return }
            let count = checks.withLock { $0 }
            #expect((count > 0) == (order == .oneAfterAnother))
            earlier = read.record as? TextRecognizer.Record
            // Vision may read a letter's case differently with other pixels around the line.
            func key(_ line: FrameContent.Line) -> String { folded(line.text).lowercased() }
            #expect(read.content.lines.map(key).sorted() == alone.content.lines.map(key).sorted(), "step \(index): read \(read.content.lines.map(\.text)), alone \(alone.content.lines.map(\.text))")
            // Each line where the frame shows it.
            for line in read.content.lines {
                #expect(alone.content.lines.contains { key($0) == key(line) && abs($0.box.midX - line.box.midX) < 0.005 && abs($0.box.midY - line.box.midY) < 0.005 }, "step \(index): \(line.text) at \(line.box)")
            }
            #expect(read.content.lines.count == visible.count, "step \(index): read \(read.content.lines.map(\.text))")
        }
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
                try await TextRecognizer.read(frame, with: TextRecognizer.passes, after: nil, noise: 0, order: .oneAfterAnother, limit: limit).content,
                try await TextRecognizer.read(frame, with: TextRecognizer.passes, after: nil, noise: 0, order: .atOnce, limit: limit).content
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
