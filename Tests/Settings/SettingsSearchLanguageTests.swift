import Foundation
import Testing
@testable import App

/// The search of Settings in languages other than English: how their text is split into
/// words and folded, which typing mistakes are forgiven, and which characters of a title a
/// match marks.
struct SettingsSearchLanguageTests {
    private func index(_ titles: [String], keywords: [String] = [], locale: String) -> SettingsSearchIndex {
        SettingsSearchIndex(entries: titles.enumerated().map { offset, title in
            .init(destination: SettingsDestination(.general, row: String(offset)), title: title, keywords: offset == 0 ? keywords : [], page: "")
        }, locale: Locale(identifier: locale))
    }

    private func found(_ query: String, in index: SettingsSearchIndex) -> [String] { index.results(for: query).map(\.title) }

    private func marked(_ query: String, in index: SettingsSearchIndex) -> [String] {
        index.results(for: query).first.map { result in result.matches.map { String(result.title[$0]) } } ?? []
    }

    @Test func germanFoldsItsSharpSAndMarksTheCharactersItCameFrom() {
        let index = index(["Straßenname anzeigen", "Überprüfung der Rechtschreibung", "Datenträgerbereinigung"], locale: "de")
        #expect(found("strasse", in: index) == ["Straßenname anzeigen"])
        // Five characters typed are the first four of the title and both halves of the fifth.
        #expect(marked("stras", in: index) == ["Straß"])
        #expect(marked("stra", in: index) == ["Stra"])
        #expect(found("uberprufung", in: index) == ["Überprüfung der Rechtschreibung"])
        #expect(marked("ÜBER", in: index) == ["Über"])
        // A swap of two neighbours is one mistake, counted in characters.
        #expect(found("überprüfnug", in: index) == ["Überprüfung der Rechtschreibung"])
        #expect(found("rechtschriebung", in: index) == ["Überprüfung der Rechtschreibung"])
        #expect(found("datentrager", in: index) == ["Datenträgerbereinigung"])
    }

    @Test func aLigatureAndAWideLetterAreTheLettersTheyStandFor() {
        let index = index(["Proﬁle ﬁnden", "ＡＢＣ Ｓｅｔｔｉｎｇｓ"], locale: "en")
        #expect(found("profile", in: index) == ["Proﬁle ﬁnden"])
        // Two characters typed are one character of the title.
        #expect(marked("fi", in: index) == ["ﬁ"])
        // One of the two characters typed for a ligature marks all of it: it cannot be marked in part.
        #expect(marked("prof", in: index) == ["Proﬁ"])
        #expect(found("abc sett", in: index) == ["ＡＢＣ Ｓｅｔｔｉｎｇｓ"])
        #expect(marked("sett", in: index) == ["Ｓｅｔｔ"])
        #expect(found("ＲＥＴ", in: self.index(["Retention Period"], locale: "en")) == ["Retention Period"])
    }

    @Test func turkishKeepsItsTwoLettersIApart() {
        let index = index(["Isı Ayarı", "İptal Et", "Açık"], locale: "tr")
        #expect(found("ısı", in: index) == ["Isı Ayarı"])
        #expect(found("ISI", in: index) == ["Isı Ayarı"])
        #expect(found("iptal", in: index) == ["İptal Et"])
        #expect(found("İPTAL", in: index) == ["İptal Et"])
        #expect(marked("ipt", in: index) == ["İpt"])
        // The dotted small letter is not the dotless capital in Turkish.
        #expect(found("isi", in: index).isEmpty)
        // The same title in English, where they are one letter.
        #expect(found("isi", in: self.index(["Isı Ayarı"], locale: "en")).isEmpty)
        #expect(found("ayari", in: self.index(["ISI AYARI"], locale: "en")) == ["ISI AYARI"])
        // Marks that are not letters of their own make no difference.
        #expect(found("acik", in: index) == ["Açık"] || found("acık", in: index) == ["Açık"])
        #expect(found("acık", in: index) == ["Açık"])
    }

    @Test func japaneseSplitsWithoutSpaces() {
        let index = index(["バッテリーの状態", "低電力モード", "ｶﾞｲﾄﾞを表示"], keywords: ["battery condition", "電池の状態"], locale: "ja")
        #expect(found("状態", in: index) == ["バッテリーの状態"])
        #expect(marked("状態", in: index) == ["状態"])
        #expect(found("バッテリ", in: index) == ["バッテリーの状態"])
        // What is typed so far may be split otherwise than the title is; it is then matched
        // as the beginning of the text from a word's start.
        #expect(marked("バッテ", in: index) == ["バッテ"])
        #expect(marked("バッテリーの状", in: index).joined() == "バッテリーの状")
        #expect(found("テリー", in: index).isEmpty)
        #expect(found("モード", in: index) == ["低電力モード"])
        // A half-width letter with its sound mark is the full-width letter.
        #expect(found("ガイド", in: index) == ["ｶﾞｲﾄﾞを表示"])
        #expect(marked("ガイ", in: index) == ["ｶﾞｲ"])
        // An English term that the translator kept among the other words finds the row.
        #expect(found("battery", in: index) == ["バッテリーの状態"])
        #expect(found("電池", in: index) == ["バッテリーの状態"])
        // A word under five characters takes no mistake.
        #expect(found("状熊", in: index).isEmpty)
        #expect(found("モート", in: index).isEmpty)
    }

    @Test func chineseSplitsWithoutSpacesAndMatchesExactly() {
        let index = index(["电池健康", "低电量模式", "保留期限"], locale: "zh-Hans")
        #expect(found("健康", in: index) == ["电池健康"])
        #expect(marked("健康", in: index) == ["健康"])
        #expect(found("电池", in: index) == ["电池健康"])
        #expect(found("电池 健康", in: index) == ["电池健康"])
        #expect(found("电池健康", in: index) == ["电池健康"])
        #expect(found("电池健", in: index) == ["电池健康"])
        #expect(marked("低电量模", in: index).joined() == "低电量模")
        #expect(found("池健康", in: index).isEmpty)
        #expect(found("模式", in: index) == ["低电量模式"])
        // One character of a word of two is its beginning.
        #expect(found("健", in: index) == ["电池健康"])
        // No mistake is forgiven in a word this short.
        #expect(found("健廉", in: index).isEmpty)
        #expect(found("电他", in: index).isEmpty)
    }

    @Test func thaiSplitsWithoutSpaces() {
        let index = index(["การตั้งค่าระบบ"], locale: "th")
        #expect(found("ระบบ", in: index) == ["การตั้งค่าระบบ"])
        #expect(marked("ระบบ", in: index) == ["ระบบ"])
    }

    @Test func arabicAndHebrewAreFoundAndMarkedByTheirOwnCharacters() {
        let arabic = index(["إعدادات النظام", "الخصوصية والأمان"], locale: "ar")
        #expect(found("النظام", in: arabic) == ["إعدادات النظام"])
        #expect(marked("النظ", in: arabic) == ["النظ"])
        #expect(found("إعدادات", in: arabic) == ["إعدادات النظام"])
        // The short vowels written over the letters do not count.
        #expect(found("النِّظام", in: arabic) == ["إعدادات النظام"])
        let hebrew = index(["הגדרות מערכת"], locale: "he")
        #expect(marked("מער", in: hebrew) == ["מער"])
    }

    @Test func aCharacterIsWhatAReaderTakesForOne() {
        // The accents are separate marks here; each letter with its mark is one character.
        let decomposed = "Re\u{301}sume\u{301} Pre\u{301}fe\u{301}rences"
        let index = index([decomposed], locale: "fr")
        #expect(found("preferences", in: index) == [decomposed])
        #expect(found("préférnces", in: index) == [decomposed])
        #expect(marked("résu", in: index) == ["Re\u{301}su"])
        #expect(marked("pref", in: index) == ["Pre\u{301}f"])
    }

    @Test func otherWordsAreOneEntrySeparatedByCommasOfAnyScript() {
        let strings = SettingsStrings(locale: Locale(identifier: "ja")) { _ in "電池、 battery life,充電，  , برق، ups" }
        #expect(strings.words("ignored") == ["電池", "battery life", "充電", "برق", "ups"])
    }
}
