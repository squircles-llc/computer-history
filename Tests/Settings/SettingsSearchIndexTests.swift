import Foundation
import Testing
@testable import App

/// The search of Settings: what the words typed find, in what order, and which parts of a
/// title they mark.
struct SettingsSearchIndexTests {
    private static let index = SettingsSearchIndex(entries: [
        .init(destination: SettingsDestination(.general, row: "general.storage"), title: "Storage", keywords: ["disk"], page: "General"),
        .init(destination: SettingsDestination(.general, row: "general.storage.retention"), title: "Retention Period", keywords: ["keep", "delete old"], group: "Storage", page: "General", note: "If you reduce the retention period, you will save more space."),
        .init(destination: SettingsDestination(.general, row: "general.storage.deleteAll"), title: "Delete All Recordings", keywords: ["erase", "reset", "data"], group: "Storage", page: "General"),
        .init(destination: SettingsDestination(.audio, row: "audio.permissions.microphone"), title: "Microphone", keywords: ["mic", "audio"], group: "Permissions", page: "Audio"),
        .init(destination: SettingsDestination(.audio, row: "audio.notSuggested.cafe"), title: "Café Noté", keywords: ["com.example.cafe"], group: "Don’t Suggest Recording For", page: "Audio"),
        .init(destination: SettingsDestination(.general, row: "general.login"), title: "Open at Login", keywords: ["startup", "launch"], page: "General"),
    ], locale: Locale(identifier: "en"))

    private func rows(_ query: String) -> [String?] { Self.index.results(for: query).map(\.destination.row) }

    @Test func aBeginningOfAWordFindsIt() {
        #expect(rows("ret") == ["general.storage.retention"])
        #expect(rows("micr") == ["audio.permissions.microphone"])
    }

    @Test func wordsMatchInAnyOrderAndAllMustMatch() {
        #expect(rows("data delete") == ["general.storage.deleteAll"])
        #expect(rows("period ret") == ["general.storage.retention"])
        #expect(rows("delete microphone").isEmpty)
    }

    @Test func caseAndDiacriticsDoNotCount() {
        #expect(rows("cafe note") == ["audio.notSuggested.cafe"])
        #expect(rows("CAFÉ") == ["audio.notSuggested.cafe"])
        #expect(rows("RETENTION") == ["general.storage.retention"])
    }

    @Test func aSmallTypingMistakeIsForgivenInALongWord() {
        #expect(rows("retntion") == ["general.storage.retention"])
        #expect(rows("micorphone") == ["audio.permissions.microphone"])
        // Two mistakes from nine letters.
        #expect(rows("micorphne") == ["audio.permissions.microphone"])
        // None under five letters, and never in the first letter.
        #expect(rows("dsta").isEmpty)
        #expect(rows("netention").isEmpty)
        #expect(SettingsSearchIndex.mistakesAllowed(in: 4) == 0 && SettingsSearchIndex.mistakesAllowed(in: 5) == 1 && SettingsSearchIndex.mistakesAllowed(in: 9) == 2)
    }

    @Test func otherWordsGroupsPanesAndNotesAreSearched() {
        #expect(rows("startup") == ["general.login"])
        #expect(rows("erase") == ["general.storage.deleteAll"])
        #expect(rows("suggest") == ["audio.notSuggested.cafe"])
        #expect(rows("space") == ["general.storage.retention"])
        #expect(rows("com.example.cafe") == ["audio.notSuggested.cafe"])
    }

    @Test func aTitleComesBeforeOtherWordsAndAGroupBeforeItsRows() {
        // "delete" is in one row's title and in another's other words.
        #expect(rows("delete") == ["general.storage.deleteAll", "general.storage.retention"])
        #expect(rows("storage") == ["general.storage", "general.storage.retention", "general.storage.deleteAll"])
        // An exact word comes before a word with a mistake.
        #expect(rows("disk") == ["general.storage"])
    }

    @Test func aResultSaysWhereItIsAndWhichPartsMatched() throws {
        let result = try #require(Self.index.results(for: "per ret").first)
        #expect(result.matches.map { String(result.title[$0]) }.sorted() == ["Per", "Ret"])
        let app = try #require(Self.index.results(for: "cafe").first)
        #expect(app.place == ["Audio", "Don’t Suggest Recording For"])
        #expect(app.matches.map { String(app.title[$0]) } == ["Café"])
        #expect(Self.index.results(for: "login").first?.place == ["General"])
        #expect(Self.index.results(for: "storage").first?.place == ["General"])
        // A match in another field marks nothing in the title.
        #expect(Self.index.results(for: "erase").first?.matches.isEmpty == true)
    }

    @Test func nothingTypedFindsNothing() {
        #expect(rows("").isEmpty)
        #expect(rows("  ").isEmpty)
        #expect(rows("zzz").isEmpty)
    }
}
