import Foundation
import Testing
@testable import App

/// The search of Settings: what the words typed find, in what order, and which parts of a
/// title they mark.
struct SettingsSearchIndexTests {
    private static let index = SettingsSearchIndex(entries: [
        .init(destination: SettingsDestination(.storage), title: "Storage", keywords: ["disk"], page: "Storage"),
        .init(destination: SettingsDestination(.storage, row: "storage.retention"), title: "Retention Period", keywords: ["keep", "delete old"], page: "Storage", note: "If you reduce the retention period, you will save more space."),
        .init(destination: SettingsDestination(.storage, row: "storage.deleteAll"), title: "Delete All Data", keywords: ["erase", "reset"], page: "Storage"),
        .init(destination: SettingsDestination(.permissions, row: "permissions.microphone"), title: "Microphone", keywords: ["mic", "audio"], page: "Permissions"),
        .init(destination: SettingsDestination(.screen, row: "screen.exclude.cafe"), title: "Café Noté", keywords: ["com.example.cafe"], group: "Exclude Apps", page: "Screen", context: "Screen > Exclude Apps"),
        .init(destination: SettingsDestination(.general, row: "general.login"), title: "Open at Login", keywords: ["startup", "launch"], page: "General", context: "General"),
    ], locale: Locale(identifier: "en"))

    private func rows(_ query: String) -> [String?] { Self.index.results(for: query).map(\.destination.row) }

    @Test func aBeginningOfAWordFindsIt() {
        #expect(rows("ret") == ["storage.retention"])
        #expect(rows("micr") == ["permissions.microphone"])
    }

    @Test func wordsMatchInAnyOrderAndAllMustMatch() {
        #expect(rows("data delete") == ["storage.deleteAll"])
        #expect(rows("period ret") == ["storage.retention"])
        #expect(rows("delete microphone").isEmpty)
    }

    @Test func caseAndDiacriticsDoNotCount() {
        #expect(rows("cafe note") == ["screen.exclude.cafe"])
        #expect(rows("CAFÉ") == ["screen.exclude.cafe"])
        #expect(rows("RETENTION") == ["storage.retention"])
    }

    @Test func aSmallTypingMistakeIsForgivenInALongWord() {
        #expect(rows("retntion") == ["storage.retention"])
        #expect(rows("micorphone") == ["permissions.microphone"])
        // Two mistakes from nine letters.
        #expect(rows("micorphne") == ["permissions.microphone"])
        // None under five letters, and never in the first letter.
        #expect(rows("dsta").isEmpty)
        #expect(rows("netention").isEmpty)
        #expect(SettingsSearchIndex.mistakesAllowed(in: 4) == 0 && SettingsSearchIndex.mistakesAllowed(in: 5) == 1 && SettingsSearchIndex.mistakesAllowed(in: 9) == 2)
    }

    @Test func otherWordsGroupsPanesAndNotesAreSearched() {
        #expect(rows("startup") == ["general.login"])
        #expect(rows("erase") == ["storage.deleteAll"])
        #expect(rows("exclude") == ["screen.exclude.cafe"])
        #expect(rows("space") == ["storage.retention"])
        #expect(rows("com.example.cafe") == ["screen.exclude.cafe"])
    }

    @Test func aTitleComesBeforeOtherWordsAndAPaneBeforeItsRows() {
        // "delete" is in one row's title and in another's other words.
        #expect(rows("delete") == ["storage.deleteAll", "storage.retention"])
        #expect(rows("storage") == [nil, "storage.retention", "storage.deleteAll"])
        // An exact word comes before a word with a mistake.
        #expect(rows("disk") == [nil])
    }

    @Test func aResultSaysWhereItIsAndWhichPartsMatched() throws {
        let result = try #require(Self.index.results(for: "per ret").first)
        #expect(result.matches.map { String(result.title[$0]) }.sorted() == ["Per", "Ret"])
        let app = try #require(Self.index.results(for: "cafe").first)
        #expect(app.context == "Screen > Exclude Apps")
        #expect(app.matches.map { String(app.title[$0]) } == ["Café"])
        #expect(Self.index.results(for: "login").first?.context == "General")
        #expect(Self.index.results(for: "storage").first?.context == nil)
        // A match in another field marks nothing in the title.
        #expect(Self.index.results(for: "erase").first?.matches.isEmpty == true)
    }

    @Test func nothingTypedFindsNothing() {
        #expect(rows("").isEmpty)
        #expect(rows("  ").isEmpty)
        #expect(rows("zzz").isEmpty)
    }
}
