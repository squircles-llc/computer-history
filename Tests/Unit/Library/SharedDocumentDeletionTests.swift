import Foundation
import Testing
@testable import App

/// A document that two apps showed keeps its entries when the windows of one app go, and the
/// index of words then names only the app whose windows are left.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SharedDocumentDeletionTests {
    /// Two windows of one document, the first in one app and the second in another, each with
    /// a picture of the same passage.
    private func record(in world: RetentionWorld) async throws {
        for (id, bundleID, name, start) in [(Int64(1), "com.example.chrome", "Chrome", 0.0), (2, "com.example.safari", "Safari", 40)] {
            try await world.library.insert(frontWindow(
                id: id, bundleID: bundleID, appName: name, windowTitle: "Budget", url: nil, displayID: 1,
                startDate: world.at(start), endDate: world.at(start + 20)
            ))
        }
        try await world.recordMovie(id: 1, [
            .init(id: 1, seconds: 5, gray: 20, window: 1, text: "quarterly rent"),
            .init(id: 2, seconds: 45, gray: 120, window: 2, text: "quarterly rent"),
        ])
        #expect(!(try await world.found("safari").isEmpty))
        #expect(!(try await world.found("chrome").isEmpty))
    }

    /// What a search finds once the windows of the second app are gone, also after the
    /// library is opened again.
    private func expectOnlyTheFirstApp(in world: RetentionWorld) async throws {
        #expect(try await world.found("safari").isEmpty)
        #expect(try await world.found("chrome") == [world.at(5)])
        #expect(try await world.found("quarterly rent") == [world.at(5)])
        #expect(try notes(in: world) == 0)
        try await world.library.close()
        let reopened = try await RetentionWorld(reopening: world.location)
        #expect(try await reopened.found("safari").isEmpty)
        #expect(try await reopened.found("chrome") == [world.at(5)])
        try await reopened.library.close()
    }

    /// How many documents wait for the index of words to give their entries again.
    private func notes(in world: RetentionWorld) throws -> Int64 {
        try world.raw.query("SELECT COUNT(*) FROM documentApplicationChange") { $0.integer(0) }.first ?? -1
    }

    @Test func aDeletedStretchTakesItsAppsNameFromTheDocument() async throws {
        let world = try await RetentionWorld()
        try await record(in: world)
        let id = try #require(try await world.library.requestDeletion(from: world.at(30), to: world.at(70)))
        try #require(try await world.library.runDeletions()[id]).requireComplete()
        try await expectOnlyTheFirstApp(in: world)
    }

    @Test func aDeletedAppsNameLeavesTheDocument() async throws {
        let world = try await RetentionWorld()
        try await record(in: world)
        try await world.library.deleteRecordings(ofApps: ["com.example.safari"]).requireComplete()
        try await expectOnlyTheFirstApp(in: world)
    }

    /// A document whose every window goes leaves nothing for the index to give again.
    @Test func aDocumentThatGoesTakesItsNote() async throws {
        let world = try await RetentionWorld()
        try await record(in: world)
        let id = try #require(try await world.library.requestDeletion(from: world.at(0), to: world.at(70)))
        try #require(try await world.library.runDeletions()[id]).requireComplete()
        #expect(try notes(in: world) == 0)
        #expect(try await world.found("quarterly").isEmpty)
        try await world.library.close()
    }

    /// A note made after the index read the notes, when every note it read went with its
    /// document, is not taken for one of them: notes are never numbered again.
    @Test func aNoteMadeAfterTheReadOnesWentIsKept() async throws {
        // The index is brought up to date only by the searches here.
        let world = try await RetentionWorld(indexAfterDeletion: { _, _ in })
        let windows: [(Int64, String, String, String, TimeInterval)] = [
            (1, "com.example.chrome", "Chrome", "Budget", 0), (2, "com.example.safari", "Safari", "Budget", 20),
            (3, "com.example.chrome", "Chrome", "Notes", 40), (4, "com.example.safari", "Safari", "Notes", 60),
        ]
        for (id, bundleID, name, title, start) in windows {
            try await world.library.insert(frontWindow(
                id: id, bundleID: bundleID, appName: name, windowTitle: title, url: nil, displayID: 1,
                startDate: world.at(start), endDate: world.at(start + 10)
            ))
        }
        try await world.recordMovie(id: 1, windows.map { .init(id: $0.0, seconds: $0.4 + 5, gray: 20, window: $0.0, text: "\($0.3) rent") })
        #expect(!(try await world.found("safari").isEmpty))
        func delete(from start: TimeInterval, to end: TimeInterval) async throws {
            let id = try #require(try await world.library.requestDeletion(from: world.at(start), to: world.at(end)))
            try #require(try await world.library.runDeletions()[id]).requireComplete()
        }
        // The Safari window of the budget goes, and the index reads the note of the budget.
        try await delete(from: 15, to: 35)
        let read = try #require(try await world.library.entriesOfDocumentsWithChangedApplications(upTo: .max))
        // The budget goes whole, with its note; then the Safari window of the notes goes.
        try await delete(from: 0, to: 15)
        #expect(try notes(in: world) == 0)
        try await delete(from: 55, to: 75)
        #expect(try notes(in: world) == 1)
        try await world.library.finishedApplicationChanges(through: read.through)
        #expect(try notes(in: world) == 1)
        #expect(try await world.found("safari").isEmpty)
        #expect(try await world.found("chrome") == [world.at(45)])
        #expect(try notes(in: world) == 0)
        try await world.library.close()
    }
}
