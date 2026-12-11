import Foundation
import Testing
@testable import App

/// People are found from the interactions the system reported, and a search about a person
/// gives the interactions with them and what was seen and heard while they took place.
@Suite(.temporaryFolder) struct PersonSearchTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private static let ana = PersonHandle(identifier: "+15550001", app: nil)
    private static let anaMail = PersonHandle(identifier: "ana@example.com", app: nil)
    private static let ben = PersonHandle(identifier: "+15550002", app: nil)
    private static let me = PersonHandle(identifier: "+15550000", app: nil)

    private static func handle(_ role: String, _ handle: PersonHandle, name: String?) -> InteractionValue.Entity {
        InteractionValue.Entity(
            role: role, type: "PersonHandle", identifier: handle.identifier, name: name,
            handleType: handle.identifier.contains("@") ? "email" : handle.app == nil ? "phone" : nil
        )
    }

    private static func contact(_ role: String, _ identifier: String, name: String?) -> InteractionValue.Entity {
        InteractionValue.Entity(role: role, type: "Person", identifier: identifier, name: name)
    }

    /// A message received from `sender`, the user's own handle among the recipients as the
    /// system gives them.
    private static func received(from sender: PersonHandle, name: String?, contact: String? = nil, others: [PersonHandle] = []) -> InteractionValue {
        var entities = [handle("senderHandle", sender, name: name)]
        if let contact { entities.append(Self.contact("sender", contact, name: name)) }
        entities += ([me] + others).map { handle("recipientHandles", $0, name: nil) }
        return InteractionValue(type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received", entities: entities)
    }

    private static func sent(to recipients: [PersonHandle], names: [String?], contact: String? = nil) -> InteractionValue {
        var entities = zip(recipients, names).map { handle("recipientHandles", $0, name: $1) }
        if let contact { entities.append(Self.contact("recipients", contact, name: names.first ?? nil)) }
        return InteractionValue(type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "sent", entities: entities)
    }

    private static func call(with handle: PersonHandle, name: String?) -> InteractionValue {
        InteractionValue(
            type: "INStartCallIntent", bundleID: "com.apple.facetime", direction: "sent",
            entities: [Self.handle("contactHandles", handle, name: name)]
        )
    }

    private func store(_ value: InteractionValue, at seconds: TimeInterval, until end: TimeInterval? = nil, in library: Library, device: Int64) async throws {
        if let end {
            _ = try await library.insert(SpanRecord(
                kind: SpanRecord.interactionKind, deviceID: device, startDate: date(seconds), endDate: date(end), resolution: 0,
                identifier: UUID().uuidString, value: StateReading.encoded(value), source: "test"
            ))
        } else {
            try await library.insert(EventRecord(
                kind: SpanRecord.interactionKind, deviceID: device, date: date(seconds), identifier: UUID().uuidString,
                value: StateReading.encoded(value), source: "test"
            ))
        }
    }

    /// Windows in front on this Mac, each with one frame that reads its words: Messages from
    /// 0 to 300 s, a note app from 300 to 1000 s, Messages again from 2000 to 2300 s. Nothing
    /// was recorded from 1000 to 2000 s.
    private func makeLibrary() async throws -> (Library, Int64) {
        let directory = TemporaryFolder.current.appending(path: "PersonSearchTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let windows: [(bundleID: String, from: TimeInterval, to: TimeInterval, words: String)] = [
            ("com.apple.MobileSMS", 0, 300, "harbor lunch plans"),
            ("com.example.notes", 300, 1000, "harbor budget notes"),
            ("com.apple.MobileSMS", 2000, 2300, "lighthouse tickets"),
        ]
        for (index, window) in windows.enumerated() {
            let id = Int64(index + 1)
            let value = WindowValue(
                bundleID: window.bundleID, applicationName: "App", title: nil, url: nil, document: nil, displayID: 1, frame: nil, isFront: true
            )
            try await library.insert(SpanRecord(
                id: id, kind: SpanRecord.windowKind, deviceID: device, startDate: date(window.from), endDate: date(window.to),
                resolution: 0, identifier: nil, value: StateReading.encoded(value), source: "test"
            ))
            try await library.insert(FrameRecord(id: id, date: date(window.from + 10), chunkID: 1, chunkIndex: index, windowSpanID: id))
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: window.words)]), forFrame: id)
        }
        try await library.sealChunk(id: 1, frameCount: windows.count, byteCount: 1)
        return (library, device)
    }

    @Test(.timeLimit(.minutes(1))) func eachHandleIsRecordedWithWhatTheSystemGaveWithIt() async throws {
        let (library, device) = try await makeLibrary()
        // Ana writes from her number and her address, both of one contact; Ben has the same
        // name as Ana on one message, and no contact; a group message from Ana lists Ben among
        // the recipients, which does not make it an interaction with Ben.
        try await store(Self.received(from: Self.ana, name: "Ana", contact: "A1:ABPerson"), at: 100, in: library, device: device)
        try await store(Self.received(from: Self.anaMail, name: "Ana Lima", contact: "A1:ABPerson"), at: 200, in: library, device: device)
        try await store(Self.sent(to: [Self.ben], names: ["Ana"]), at: 150, in: library, device: device)
        try await store(Self.received(from: Self.ana, name: "Ana", others: [Self.ben]), at: 250, in: library, device: device)
        // An app's own identifier holds only in that app.
        let slack = PersonHandle(identifier: "U123", app: "com.tinyspeck.chatlyio")
        let slackMessage = InteractionValue(
            type: "INSendMessageIntent", bundleID: "com.tinyspeck.chatlyio", direction: "received",
            entities: [InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "U123", name: "Cy")]
        )
        try await store(slackMessage, at: 50, in: library, device: device)

        // The library joins no handles, not even those the system named one contact with:
        // which are one person's is for the user's contacts to say (PeopleDirectoryTests).
        let handles = try await library.personHandles()
        #expect(handles.map(\.handle) == [Self.ana, Self.anaMail, Self.ben, slack])
        #expect(handles.map(\.name) == ["Ana", "Ana Lima", "Ana", "Cy"])
        #expect(handles.map(\.lastDate) == [date(250), date(200), date(150), date(50)])
        #expect(handles.map(\.contacts) == [["A1:ABPerson"], ["A1:ABPerson"], [], []])
        #expect(handles.map(\.bundleID) == ["com.apple.MobileSMS", "com.apple.MobileSMS", "com.apple.MobileSMS", "com.tinyspeck.chatlyio"])
        #expect(try await library.hasPersonHandles())
        #expect(try await library.personHandleApps()[slack] == ["com.tinyspeck.chatlyio"])
        // The recipients of a message received are not people it was with: only the sender is.
        let withBen = try await library.interactions(with: [Self.ben])
        #expect(withBen.map(\.date) == [date(150)])
        let withAna = try await library.interactions(with: [Self.ana, Self.anaMail])
        #expect(withAna.map(\.date) == [date(250), date(200), date(100)])
        // Apps keep the interactions to theirs, in any case; a site keeps none.
        #expect(try await library.interactions(with: [Self.ana], windows: WindowCondition(bundleIDs: ["com.apple.mobilesms"])).count == 2)
        #expect(try await library.interactions(with: [Self.ana], windows: WindowCondition(bundleIDs: ["com.example.notes"])).isEmpty)
        #expect(try await library.interactions(with: [Self.ana], windows: WindowCondition(hosts: ["example.org"])).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aPersonAloneGivesTheInteractionsNewestFirst() async throws {
        let (library, device) = try await makeLibrary()
        try await store(Self.received(from: Self.ana, name: "Ana"), at: 100, in: library, device: device)
        try await store(Self.call(with: Self.ana, name: "Ana"), at: 400, until: 900, in: library, device: device)
        // On another device while this Mac recorded nothing.
        try await store(Self.received(from: Self.ana, name: "Ana"), at: 1500, in: library, device: device)
        try await store(Self.received(from: Self.ben, name: "Ben"), at: 2100, in: library, device: device)

        let results = try await library.search(SearchQuery(handles: [Self.ana]))
        #expect(results.map(\.date) == [date(1500), date(400), date(100)])
        #expect(results.map { $0.interaction?.value.title } == ["Message from Ana", "Call to Ana", "Message from Ana"])
        // A moment this Mac recorded opens with its frame; one in a gap of the timeline has none.
        #expect(results.map(\.frame?.id) == [nil, 2, 1])
        #expect(Set(results.map(\.id)).count == 3)
        // A period keeps the interactions in it.
        #expect(try await library.search(SearchQuery(period: DateInterval(start: date(0), end: date(1000)), handles: [Self.ana])).map(\.date) == [date(400), date(100)])
    }

    @Test(.timeLimit(.minutes(1))) func wordsBesideAPersonSearchTheStretchesAboutThem() async throws {
        let (library, device) = try await makeLibrary()
        // A message while Messages was in front holds the whole stretch it was in front; the
        // call holds its own length.
        try await store(Self.received(from: Self.ana, name: "Ana"), at: 100, in: library, device: device)
        try await store(Self.received(from: Self.ben, name: "Ben"), at: 2100, in: library, device: device)
        #expect(Set(try await library.search(SearchQuery(text: "harbor")).compactMap(\.frame?.id)) == [1, 2])
        let aboutAna = try await library.search(SearchQuery(text: "harbor", handles: [Self.ana]))
        #expect(aboutAna.compactMap(\.frame?.id) == [1])
        #expect(aboutAna.allSatisfy { $0.interaction == nil })
        #expect(try await library.search(SearchQuery(text: "lighthouse", handles: [Self.ana])).isEmpty)
        #expect(try await library.search(SearchQuery(text: "lighthouse", handles: [Self.ben])).compactMap(\.frame?.id) == [3])

        try await store(Self.call(with: Self.ana, name: "Ana"), at: 305, until: 900, in: library, device: device)
        #expect(Set(try await library.search(SearchQuery(text: "harbor", handles: [Self.ana])).compactMap(\.frame?.id)) == [1, 2])
        // Words that name the interactions find them too.
        let calls = try await library.search(SearchQuery(text: "call", handles: [Self.ana]))
        #expect(calls.compactMap { $0.interaction?.value.title } == ["Call to Ana"])
        // A period keeps the stretches to it.
        let early = DateInterval(start: date(0), end: date(200))
        #expect(try await library.search(SearchQuery(text: "harbor", period: early, handles: [Self.ana])).compactMap(\.frame?.id) == [1])
    }

    @Test func theInteractionsAreOneMoreOrderInTheMerge() {
        let frame = { (id: Int64) in
            FrameReference(id: id, date: start, chunkRelativePath: "1.mov", chunkIndex: Int(id), bundleID: "a", appName: "a", windowTitle: nil, url: nil)
        }
        let interaction = { (id: Int64) in
            SearchResult(interaction: InteractionRecord(
                row: .event(id), deviceID: 1, date: start, endDate: nil,
                value: InteractionValue(type: "INSendMessageIntent", direction: "received", entities: [])
            ), frame: nil)
        }
        let results = [1, 2, 3].map { SearchResult(frame: frame($0), date: start, matches: []) }
        // What two orders found stays above the first interaction; equal votes keep the
        // earlier order first.
        let votes = [Library.vote(at: 0) * 2, Library.vote(at: 1), Library.vote(at: 5)]
        let merged = Library.merging(results, votes: votes, with: [interaction(10), interaction(11)])
        #expect(merged.map(\.id) == [.frame(1), .interaction(.event(10)), .frame(2), .interaction(.event(11)), .frame(3)])
    }

    @Test func wordsNameAnInteractionByItsKindPeopleAndGroup() {
        let message = InteractionRecord(
            row: .event(1), deviceID: 1, date: start, endDate: nil,
            value: InteractionValue(
                type: "INSendMessageIntent", direction: "received",
                entities: [
                    InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "+1", name: "Ana Lima"),
                    InteractionValue.Entity(role: "speakableGroupName", type: "MessageGroup", name: "Climbing Club"),
                ]
            )
        )
        #expect(Library.interactions([message], naming: ["message", "lim"]).count == 1)
        #expect(Library.interactions([message], naming: ["climbing"]).count == 1)
        #expect(Library.interactions([message], naming: ["call"]).isEmpty)
    }

    /// The people of the interactions stored before the version that keeps them are found
    /// from their values.
    @Test(.timeLimit(.minutes(1))) func interactionsStoredBeforeGetTheirPeople() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PersonSearchTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, from: 0, to: 32, device: .current)
            try database.run("INSERT INTO device (id, identifier, model) VALUES (9, 'OTHER', 'Test1,1')")
            try database.run(
                "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES ('interaction', 9, ?, 'a', ?, 'test')",
                date(10), StateReading.encoded(Self.received(from: Self.ana, name: "Ana", contact: "A1:ABPerson"))
            )
            try database.run(
                "INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source) VALUES ('interaction', 9, ?, ?, 0, 'b', ?, 'test')",
                date(20), date(80), StateReading.encoded(Self.call(with: Self.anaMail, name: "Ana"))
            )
            // Another kind of event holds no people.
            try database.run(
                "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES ('notification', 9, ?, 'c', '{}', 'test')", date(30)
            )
            try Library.migrate(database, at: location, from: 32, to: 33, device: .current)
            let rows = try database.query(
                "SELECT spanID IS NOT NULL, handle, app, contact, name FROM interactionHandle ORDER BY handle"
            ) { "\($0.bool(0)) \($0.text(1)) \($0.optionalText(2) ?? "-") \($0.optionalText(3) ?? "-") \($0.optionalText(4) ?? "-")" }
            #expect(rows == ["false +15550001 - A1:ABPerson Ana", "true ana@example.com - - Ana"])
            // The rows go with their interaction.
            try database.execute("DELETE FROM event WHERE kind = 'interaction'")
            #expect(try database.query("SELECT COUNT(*) FROM interactionHandle") { $0.integer(0) } == [1])
        }
        let library = try Library(location: location)
        #expect(try await library.personHandles().map(\.handle) == [Self.anaMail])
    }
}
