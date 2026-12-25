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
}
