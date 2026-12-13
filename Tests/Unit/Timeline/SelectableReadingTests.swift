import Testing
@testable import App

/// The index stands for an entire analysis, with its own selection geometry.
struct SelectableReadingTests {
    private func chosen(_ first: String?, _ second: String?) -> Int? {
        FrameView.selectableReading(first: 0, second: 1) { $0 == 0 ? first : second }
    }

    @Test func anEmptySecondReadingCannotDisplaceTheOnlyText() {
        for text in ["Open 검색", "Open ไฟล์", "Open Файл", "Open 目"] {
            #expect(chosen(text, nil) == 0)
            #expect(chosen(text, "") == 0)
        }
    }

    @Test func onlySelectableResultsCanWin() {
        #expect(chosen(nil, nil) == nil)
        #expect(chosen("", nil) == 0)
        #expect(chosen(nil, "") == 1)
        #expect(chosen("", "") == 1)
        #expect(chosen("", "Open 검색") == 1)
        #expect(chosen(nil, "Open 검색") == 1)
        #expect(FrameView.selectableReading(first: 0, second: nil) { _ in "Open 검색" } == 0)
        #expect(FrameView.selectableReading(first: 0, second: nil) { _ in nil } == nil)
    }

    @Test func twoReadingsKeepTheirScriptPreferenceAndOrder() {
        #expect(chosen("Open 目", "Open 검색") == 1)
        #expect(chosen("Open 冰镇馒头", "Open Qx2") == 0)
        #expect(chosen("Open カナ", "Open EN") == 0)
        #expect(chosen("Open 파일", "Open 검색") == 1)
        #expect(chosen("Open 目", "Open 目") == 1)
    }
}
