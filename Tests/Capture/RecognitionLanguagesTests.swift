import Foundation
import Testing
@testable import App

/// The languages text recognition expects, from the languages the user prefers.
struct RecognitionLanguagesTests {
    /// Languages a reader might have models for, named as Vision names them.
    private static let names = ["en-US", "fr-FR", "de-DE", "zh-Hans", "zh-Hant", "yue-Hant", "ko-KR", "ja-JP", "ar-SA"]
    private let supported = names.map(Locale.Language.init(identifier:))

    /// The languages chosen for `preferred`, as the supported languages are named above.
    private func ordered(_ preferred: [String]) -> [String] {
        RecognitionLanguages.ordered(preferred: preferred, supported: supported).map { language in
            supported.firstIndex(of: language).map { Self.names[$0] } ?? "?"
        }
    }

    @Test func theUsersLanguagesAreKeptInTheirOrder() {
        #expect(ordered(["en-US"]) == ["en-US"])
        #expect(ordered(["fr-CA", "en-GB", "de-AT"]) == ["fr-FR", "en-US", "de-DE"])
    }

    @Test func theFirstLanguageWrittenInChineseCharactersKanaOrHangulGoesFirst() {
        #expect(ordered(["en-US", "zh-Hans-US"]) == ["zh-Hans", "en-US"])
        #expect(ordered(["en-GB", "ja-JP"]) == ["ja-JP", "en-US"])
        #expect(ordered(["fr-FR", "ko-KR", "zh-Hans-CN"]) == ["ko-KR", "fr-FR", "zh-Hans"])
    }

    @Test func aLanguageIsMatchedByItsScriptAndThenByItsRegion() {
        // Chinese of Hong Kong is written in traditional characters.
        #expect(ordered(["zh-HK", "en"]) == ["zh-Hant", "en-US"])
        #expect(ordered(["zh-Hant-TW", "zh-Hans-CN"]) == ["zh-Hant", "zh-Hans"])
        // Cantonese is a language of its own.
        #expect(ordered(["yue-Hant-HK"]) == ["yue-Hant"])
    }

    @Test func languagesWithoutAModelAndRepeatsAreLeftOut() {
        #expect(ordered(["el-GR", "en-US", "en-GB", "ar-EG"]) == ["en-US", "ar-SA"])
        #expect(ordered(["he-IL"]).isEmpty)
        #expect(ordered([]).isEmpty)
    }
}
