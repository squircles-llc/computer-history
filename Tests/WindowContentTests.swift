import Foundation
import Testing
@testable import App

/// The text of windows, read from the accessibility tree and stored in blocks.
@Suite struct WindowContentTests {
    @Test func anElementBecomesALineWithItsRoleAndText() {
        #expect(WindowContentReader.lines(role: "AXButton", subrole: nil, title: "Send", value: nil, description: "Send message", depth: 2)
            == ["  Button: Send | Send message"])
        #expect(WindowContentReader.lines(role: "AXGroup", subrole: nil, title: "", value: nil, description: nil, depth: 1).isEmpty)
        // The same words in title and value are said once.
        #expect(WindowContentReader.lines(role: "AXStaticText", subrole: nil, title: "Inbox", value: "Inbox", description: nil, depth: 0)
            == ["StaticText: Inbox"])
    }

    @Test func aLongValueIsOneLinePerLine() {
        #expect(WindowContentReader.lines(role: "AXTextArea", subrole: nil, title: nil, value: "first\nsecond\n\nthird", description: nil, depth: 1)
            == [" TextArea: first", "  second", "  third"])
    }

    @Test func whatAPasswordFieldHoldsIsLeftOut() {
        #expect(WindowContentReader.lines(role: "AXTextField", subrole: "AXSecureTextField", title: "Password", value: "hunter2", description: nil, depth: 0)
            == ["TextField: Password"])
    }

    @Test func blocksElsewhereStayWhenOnePlaceChanges() {
        let lines = (0..<400).map { "line number \($0) of the document" }
        var changed = lines
        changed[200] = "a line that was rewritten"
        changed.insert("a line that was added", at: 201)
        let before = TextBlocks.split(lines)
        let after = TextBlocks.split(changed)
        #expect(before.joined(separator: "\n") == lines.joined(separator: "\n"))
        #expect(before.count > 6)
        // All but the blocks around the change are the same text, so they are stored once.
        #expect(Set(after).subtracting(before).count <= 2)
    }

    @Test func aBlockIsStoredOnceAndGoesWithItsSpan() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "WindowContentTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try Library(location: LibraryLocation(directory: directory))
        let first = try await library.blockIDs(for: ["alpha", "beta"])
        let second = try await library.blockIDs(for: ["beta", "gamma", "alpha"])
        #expect(second == [first[1], second[1], first[0]])
        #expect(try await library.blockTexts(second) == ["beta", "gamma", "alpha"])

        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let value = WindowContentValue(bundleID: "com.example.editor", blocks: [first[0]], elementCount: 3, isTruncated: nil)
        _ = try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date, endDate: date.addingTimeInterval(10), resolution: 5,
            identifier: nil, value: StateReading.encoded(value), source: "test"
        ))
        // Deleting old recordings keeps the block a remaining span names and drops the rest.
        try await library.purge(before: date)
        #expect(try await library.blockTexts(second) == ["alpha"])
        try await library.purge(before: date.addingTimeInterval(60))
        #expect(try await library.blockTexts(second).isEmpty)
    }

    @Test func aWindowIsReadAgainOnlyWhenItMayHaveChanged() {
        // Input since the last read: read again.
        #expect(WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.05, sinceLastInput: 1))
        // Nobody touched the Mac: wait, but not for ever.
        #expect(!WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.05, sinceLastInput: 20))
        #expect(WindowContentSource.isDue(sinceLastRead: 30, lastDuration: 0.05, sinceLastInput: 300))
        // An app that took long to answer is asked less often.
        #expect(!WindowContentSource.isDue(sinceLastRead: 5, lastDuration: 0.3, sinceLastInput: 1))
        #expect(WindowContentSource.isDue(sinceLastRead: 12, lastDuration: 0.3, sinceLastInput: 1))
    }
}
