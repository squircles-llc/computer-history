import CoreGraphics
import Testing
@testable import App

/// Which of a tile's two readings each line is kept from (`TextRecognizer.chosen(first:second:)`).
struct ReadingChoiceTests {
    private func line(_ text: String, x: Double = 0.1, y: Double = 0.1, width: Double = 0.3) -> RecognitionTiles.Reading {
        let box = CGRect(x: x, y: y, width: width, height: 0.01)
        return RecognitionTiles.Reading(text: text, box: box) { [] }
    }

    /// A Chinese phrase inside a Latin line, which the second reading gives as Latin or
    /// Cyrillic letters, is kept from the reading with Chinese first.
    @Test func aChinesePhraseIsKeptFromTheFirst() {
        let kept = TextRecognizer.chosen(
            first: [line("re: “冰镇馒头” is gibberish"), line("Then “周末爬山” was misread", y: 0.3)],
            second: [line("re: \">ktte*\" is gibberish"), line("Then \"EЖЛЕШ\" was misread", y: 0.3)]
        )
        #expect(kept.map(\.text) == ["re: “冰镇馒头” is gibberish", "Then “周末爬山” was misread"])
    }

    /// Korean misread as Chinese characters, over a shorter box, gives way to the second
    /// reading; so does any line in a script without Chinese characters.
    @Test func otherScriptsAreKeptFromTheSecond() {
        let kept = TextRecognizer.chosen(
            first: [line("只合4乐。", width: 0.1), line("Встреча", y: 0.3)],
            second: [line("오늘 오후 세 시에 회의가 있습니다."), line("Встреча перенесена", y: 0.3)]
        )
        #expect(kept.map(\.text) == ["오늘 오후 세 시에 회의가 있습니다.", "Встреча перенесена"])
    }

    /// A line only one of the readings found is kept.
    @Test func aLineOnlyOneFoundIsKept() {
        let kept = TextRecognizer.chosen(first: [line("会议室", y: 0.5)], second: [line("파일 편집 보기")])
        #expect(Set(kept.map(\.text)) == ["파일 편집 보기", "会议室"])
    }
}
