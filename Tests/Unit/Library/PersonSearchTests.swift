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

    private static func person(_ handles: PersonHandle..., name: String? = nil) -> SearchPerson { SearchPerson(handles: Set(handles), name: name) }

    /// A message received from `sender`, the user's own handle among the recipients as the
    /// system gives them, in the conversation of the two, or in a group with `others`.
    private static func received(
        from sender: PersonHandle, name: String?, contact: String? = nil, others: [PersonHandle] = [], group: String? = nil
    ) -> InteractionValue {
        var entities = [handle("senderHandle", sender, name: name)]
        if let contact { entities.append(Self.contact("sender", contact, name: name)) }
        entities += ([me] + others).map { handle("recipientHandles", $0, name: $0 == me ? "Me Myself" : nil) }
        if let group { entities.append(InteractionValue.Entity(role: "speakableGroupName", type: "MessageGroup", name: group)) }
        return InteractionValue(
            type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received",
            groupIdentifier: others.isEmpty ? "any;-;\(sender.identifier)" : "any;+;chat1", isGroup: !others.isEmpty, entities: entities
        )
    }

    /// A message sent, as the system reports one now: with no conversation.
    private static func sent(to recipients: [PersonHandle], names: [String?], contact: String? = nil) -> InteractionValue {
        var entities = zip(recipients, names).map { handle("recipientHandles", $0, name: $1) }
        if let contact { entities.append(Self.contact("recipients", contact, name: names.first ?? nil)) }
        return InteractionValue(
            type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "sent", groupIdentifier: "", isGroup: recipients.count > 1,
            entities: entities
        )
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

    /// Windows in front on this Mac, each with one frame that reads its words: Messages
    /// titled "Ana" from 0 to 300 s, a note app from 300 to 1000 s, Messages titled "Ben" from
    /// 2000 to 2300 s. Nothing was recorded from 1000 to 2000 s.
    private func makeLibrary() async throws -> (Library, Int64) {
        let directory = TemporaryFolder.current.appending(path: "PersonSearchTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let windows: [(bundleID: String, title: String?, from: TimeInterval, to: TimeInterval, words: String)] = [
            ("com.apple.MobileSMS", "Ana", 0, 300, "harbor lunch plans"),
            ("com.example.notes", nil, 300, 1000, "harbor budget notes"),
            ("com.apple.MobileSMS", "Ben", 2000, 2300, "lighthouse tickets"),
        ]
        for (index, window) in windows.enumerated() {
            let id = Int64(index + 1)
            let value = WindowValue(
                bundleID: window.bundleID, applicationName: "App", title: window.title, url: nil, document: nil, displayID: 1, frame: nil, isFront: true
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

    @Test(.timeLimit(.minutes(1))) func speechStartsAtTheFirstWordInsideEitherCall() async throws {
        let (library, device) = try await makeLibrary()
        let sound = try await library.beginSound(.system, at: date(28))
        try await library.endSound(id: sound.id, at: date(44), byteCount: 1)
        try await library.storeTestSpeech(
            [HeardSpeech(startDate: date(28), endDate: date(44), text: "Lemonade")],
            forSound: sound.id, deviceID: device
        )
        for from in [30.0, 40.0] {
            try await store(Self.call(with: Self.ana, name: "Ana"), at: from, until: from + 2, in: library, device: device)
        }
        var query = SearchQuery(text: "lemonade", people: [Self.person(Self.ana)])
        #expect(try await library.search(query).map(\.date) == [date(30)])
        query.period = DateInterval(start: date(32), end: date(40))
        #expect(try await library.search(query).isEmpty)
        #expect(try await library.stretches(ofInteractionsWith: query.handles, period: query.period, own: []).isEmpty)
        query.period = DateInterval(start: date(31), end: date(38))
        #expect(try await library.search(query).map(\.date) == [date(31)])
        // The call itself started before this period.
        #expect(try await library.search(SearchQuery(period: query.period, people: query.people)).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func windowTextUsesTheEarlierCallWhenTheNextPictureIsBetweenCalls() async throws {
        let (library, device) = try await makeLibrary()
        try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: date(301), endDate: date(340), resolution: 0, identifier: nil,
            value: StateReading.encoded(WindowContentValue(bundleID: "com.example.notes", elementCount: 1)), source: "test"
        ), text: TextReading(windowLines: ["Hawfinch"]))
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(325)))
        try await library.insert(FrameRecord(id: 4, date: date(325), chunkID: 2, chunkIndex: 0, windowSpanID: 2))
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        for from in [305.0, 330.0] {
            try await store(Self.call(with: Self.ana, name: nil), at: from, until: from + 10, in: library, device: device)
        }
        var query = SearchQuery(text: "hawfinch", people: [Self.person(Self.ana)])
        #expect(try await library.search(query).compactMap(\.frame?.id) == [2])
        query.period = DateInterval(start: date(315), end: date(340))
        #expect(try await library.search(query).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func eachHandleIsRecordedWithWhatTheSystemGaveWithIt() async throws {
        let (library, device) = try await makeLibrary()
        // Ana writes from her number and her address, both of one contact; Ben has the same
        // name as Ana on one message, and no contact; a group message from Ana lists Ben among
        // the recipients, which makes it an interaction with Ben too.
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
        // The user's own handle, the one recipient in the conversations of two, is no person.
        #expect(try await library.ownHandles() == [Self.me])
        #expect(handles.map(\.handle) == [Self.ana, Self.ben, Self.anaMail, slack])
        #expect(handles.map(\.name) == ["Ana", "Ana", "Ana Lima", "Cy"])
        #expect(handles.map(\.lastDate) == [date(250), date(250), date(200), date(50)])
        #expect(handles.map(\.contacts) == [["A1:ABPerson"], [], ["A1:ABPerson"], []])
        #expect(handles.map(\.bundleID) == ["com.apple.MobileSMS", "com.apple.MobileSMS", "com.apple.MobileSMS", "com.tinyspeck.chatlyio"])
        #expect(try await library.hasPersonHandles())
        // A handle known only from an excluded app is not given.
        let chat = ExcludedApps([" com.tinyspeck.ChatlyIO"], counterparts: { _ in [] })
        #expect(try await Library.$hiddenApps.withValue(chat) { try await library.personHandles() }.map(\.handle) == [Self.ana, Self.ben, Self.anaMail])
        // One that another app used too keeps only what the other app gave with it.
        let vault = InteractionValue(
            type: "INSendMessageIntent", bundleID: "com.example.vault", direction: "received",
            entities: [InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: Self.ben.identifier, name: "Benedict Secret")]
        )
        try await store(vault, at: 300, in: library, device: device)
        let shown = try await Library.$hiddenApps.withValue(ExcludedApps(["com.example.vault"], counterparts: { _ in [] })) { try await library.personHandles() }
        let ben = try #require(shown.first { $0.handle == Self.ben })
        #expect(ben.name == "Ana" && ben.lastDate == date(250) && ben.bundleID == "com.apple.MobileSMS")
        #expect(try await library.personHandles().first?.name == "Benedict Secret")
        // A message that a group received is with each member the record lists.
        let withBen = try await library.interactions(with: [Self.ben])
        #expect(withBen.map(\.date) == [date(250), date(150)])
        let withAna = try await library.interactions(with: [Self.ana, Self.anaMail])
        #expect(withAna.map(\.date) == [date(250), date(200), date(100)])
        // Apps keep the interactions to theirs, in any case; a site keeps none.
        #expect(try await library.interactions(with: [Self.ana], windows: WindowCondition(bundleIDs: ["com.apple.mobilesms"])).count == 2)
        // A message is of the conversation the system named, and one sent without a name of none.
        #expect(withAna.map(\.value.conversationIdentifier) == ["any;+;chat1", "any;-;ana@example.com", "any;-;+15550001"])
        #expect(withBen.map(\.value.conversationIdentifier) == ["any;+;chat1", nil])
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

        let results = try await library.search(SearchQuery(people: [Self.person(Self.ana)]))
        #expect(results.map(\.date) == [date(1500), date(400), date(100)])
        #expect(results.map { $0.interaction?.value.title } == ["Message from Ana", "Call to Ana", "Message from Ana"])
        // A moment this Mac recorded opens with its frame; one in a gap of the timeline has none.
        #expect(results.map(\.frame?.id) == [nil, 2, 1])
        #expect(Set(results.map(\.id)).count == 3)
        // A period keeps the interactions in it.
        #expect(try await library.search(SearchQuery(period: DateInterval(start: date(0), end: date(1000)), people: [Self.person(Self.ana)])).map(\.date) == [date(400), date(100)])
    }

    @Test(.timeLimit(.minutes(1))) func wordsBesideAPersonSearchTheStretchesAboutThem() async throws {
        let (library, device) = try await makeLibrary()
        // A message while Messages was in front holds the whole stretch it was in front; the
        // call holds its own length.
        try await store(Self.received(from: Self.ana, name: "Ana"), at: 100, in: library, device: device)
        try await store(Self.received(from: Self.ben, name: "Ben"), at: 2100, in: library, device: device)
        #expect(Set(try await library.search(SearchQuery(text: "harbor")).compactMap(\.frame?.id)) == [1, 2])
        let aboutAna = try await library.search(SearchQuery(text: "harbor", people: [Self.person(Self.ana)]))
        #expect(aboutAna.compactMap(\.frame?.id) == [1])
        #expect(aboutAna.allSatisfy { $0.interaction == nil })
        // The window of the conversation is read under its title, which holds her name; no
        // text holds both words, so the index gives what holds either, and hers is what holds the name.
        let lighthouse = try await library.search(SearchQuery(text: "lighthouse", people: [Self.person(Self.ana)]))
        #expect(lighthouse.map(\.frame?.id) == [1])
        #expect(lighthouse.allSatisfy { $0.nameMatch == nil })
        #expect(try await library.search(SearchQuery(text: "lighthouse", people: [Self.person(Self.ben)])).compactMap(\.frame?.id) == [3])

        try await store(Self.call(with: Self.ana, name: "Ana"), at: 305, until: 900, in: library, device: device)
        #expect(Set(try await library.search(SearchQuery(text: "harbor", people: [Self.person(Self.ana)])).compactMap(\.frame?.id)) == [1, 2])
        // Words that name the interactions find them too.
        let calls = try await library.search(SearchQuery(text: "call", people: [Self.person(Self.ana)]))
        #expect(calls.compactMap { $0.interaction?.value.title } == ["Call to Ana"])
        // A period keeps the stretches to it.
        let early = DateInterval(start: date(0), end: date(200))
        #expect(try await library.search(SearchQuery(text: "harbor", period: early, people: [Self.person(Self.ana)])).compactMap(\.frame?.id) == [1])
    }

    @Test(.timeLimit(.minutes(1))) func aFrameAtTheEndOfACallIsOutsideTheCall() async throws {
        let (library, device) = try await makeLibrary()
        try await store(Self.call(with: Self.ana, name: "Ana"), at: 305, until: 310, in: library, device: device)
        let results = try await library.search(SearchQuery(text: "budget", people: [Self.person(Self.ana)]))
        #expect(!results.contains { $0.frame?.id == 2 })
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
        // What two orders found stays above the first interaction; among equal votes the
        // earlier order, the interactions, comes first.
        let votes = [Library.vote(at: 0) * 2, Library.vote(at: 1), Library.vote(at: 5)]
        let interactions = [interaction(10), interaction(11)].enumerated().map { (result: $1, votes: Library.vote(at: $0)) }
        let merged = Library.merging([interactions, zip(results, votes).map { (result: $0, votes: $1) }])
        #expect(merged.map(\.id) == [.frame(1), .interaction(.event(10)), .interaction(.event(11)), .frame(2), .frame(3)])
        // What two orders hold has the votes of both.
        let twice = Library.merging([interactions, interactions.reversed().enumerated().map { (result: $1.result, votes: Library.vote(at: $0)) }])
        #expect(twice.map(\.id) == [.interaction(.event(10)), .interaction(.event(11))])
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
        #expect(Library.values([message.value], naming: ["message", "lim"]) == [0])
        #expect(Library.values([message.value], naming: ["climbing"]) == [0])
        #expect(Library.values([message.value], naming: ["call"]).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aMessageHoldsItsWindowOnlyWhenTheTitleNamesAParty() async throws {
        let (library, device) = try await makeLibrary()
        // Ben writes while the window of the conversation with Ana is in front: the window
        // shows another conversation, and the message holds no stretch.
        try await store(Self.received(from: Self.ben, name: "Ben"), at: 100, in: library, device: device)
        #expect(try await library.stretches(ofInteractionsWith: [Self.ben], own: [Self.me]).isEmpty)
        // Even a matching title no longer holds at the moment the window closes.
        try await store(Self.received(from: Self.ben, name: "Ben"), at: 2300, in: library, device: device)
        #expect(try await library.stretches(ofInteractionsWith: [Self.ben], own: [Self.me]).isEmpty)
        // Ana writes then too, and later to a group whose name the window has.
        try await store(Self.received(from: Self.ana, name: "Ana"), at: 110, in: library, device: device)
        try await store(Self.received(from: Self.ana, name: "Ana Lima", others: [Self.anaMail], group: "Ben"), at: 2100, in: library, device: device)
        let fromAna = try await library.interactions(with: [Self.ana])
        #expect(try await library.stretches(ofInteractionsWith: [Self.ana], own: [Self.me]) == [
            DateInterval(start: date(0), end: date(300)), DateInterval(start: date(2000), end: date(2300)),
        ])
        // The user's own name is no name of a party: a window titled with it shows another conversation.
        #expect(fromAna[0].value.partyNames(apartFrom: [Self.me]) == ["Ana Lima", "Ben"])
        #expect(fromAna[0].value.partyNames(apartFrom: []) == ["Ana Lima", "Ben", "Me Myself"])
    }

    @Test(.timeLimit(.minutes(1))) func aWindowMatchUsesItsLastViewableFrameWithoutAnExcludedWindowBehindIt() async throws {
        let (library, device) = try await makeLibrary()
        try await store(Self.received(from: Self.ana, name: "Ana"), at: 1500, in: library, device: device)
        let app = "com.apple.MobileSMS"
        try await library.insert(frontWindow(
            id: 4, bundleID: app, appName: "Messages", windowTitle: "Ana", url: "https://chat.example.org",
            displayID: 1, startDate: date(2400), endDate: date(2450)
        ))
        let behind = WindowValue(
            bundleID: "Private", applicationName: "Private", title: nil, url: nil, displayID: 1, frame: nil, isFront: false
        )
        try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: date(2420), endDate: date(2430),
            resolution: 0, identifier: nil, value: StateReading.encoded(behind), source: "test"
        ))
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(2400)))
        try await library.insert(FrameRecord(id: 4, date: date(2410), chunkID: 2, chunkIndex: 0, windowSpanID: 4))
        try await library.insert(FrameRecord(id: 5, date: date(2420), chunkID: 2, chunkIndex: 1, windowSpanID: 4))
        try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        try await library.insert(ChunkRecord(id: 3, relativePath: "3.mov", displayID: 1, width: 10, height: 10, startDate: date(2430)))
        try await library.insert(FrameRecord(id: 6, date: date(2430), chunkID: 3, chunkIndex: 0, windowSpanID: 4))

        // An app search considers every window. A person search asks only for windows with matching titles.
        let period = DateInterval(start: date(2410), end: date(2430))
        var query = SearchQuery(bundleIDs: [app], hosts: ["chat.example.org"], period: period)
        #expect(try await library.search(query).map(\.id) == [.frame(5)])
        for people in [[], [Self.person(Self.ana)]] {
            query.people = people
            query.period = period
            #expect(try await library.search(query, hiding: ["private"]).map(\.id) == [.frame(4)])
            query.period = DateInterval(start: date(2420), end: date(2430))
            #expect(try await library.search(query, hiding: ["private"]).isEmpty)
        }
        try await library.sealChunk(id: 3, frameCount: 1, byteCount: 1)
        for people in [[], [Self.person(Self.ana)]] {
            query.people = people
            query.period = period
            #expect(try await library.search(query, hiding: ["private"]).map(\.id) == [.frame(6)])
            query.period = DateInterval(start: date(2410), end: date(2420))
            #expect(try await library.search(query, hiding: ["private"]).map(\.id) == [.frame(4)])
            query.hosts = ["other.example.org"]
            #expect(try await library.search(query, hiding: ["private"]).isEmpty)
            query.hosts = ["chat.example.org"]
        }
    }

    @Test(.timeLimit(.minutes(1))) func aNameFindsWindowsTitledWithItAndTextThatHoldsIt() async throws {
        let (library, device) = try await makeLibrary()
        // Ana wrote once, on another device. The window titled "Ana" held no message.
        try await store(Self.received(from: Self.ana, name: "Ana"), at: 1500, in: library, device: device)
        // A note names her.
        let value = WindowValue(bundleID: "com.example.notes", applicationName: "App", title: nil, url: nil, document: nil, displayID: 1, frame: nil, isFront: true)
        try await library.insert(SpanRecord(
            id: 4, kind: SpanRecord.windowKind, deviceID: device, startDate: date(2300), endDate: date(2400), resolution: 0, identifier: nil,
            value: StateReading.encoded(value), source: "test"
        ))
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(2300)))
        try await library.insert(FrameRecord(id: 4, date: date(2310), chunkID: 2, chunkIndex: 0, windowSpanID: 4))
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "ask Ana about the harbor")]), forFrame: 4)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)

        let ana = Self.person(Self.ana)
        #expect(try await library.names(of: ana, own: [Self.me]) == [PersonName(name: "Ana", isShared: false)])
        // Alone, the person gives the message, the window titled with the name at its time,
        // and the text that holds the name, each said to be what it is.
        let alone = try await library.search(SearchQuery(people: [ana]))
        #expect(alone.map(\.id) == [.interaction(.event(1)), .frame(4), .frame(1)])
        #expect(alone.map(\.nameMatch?.place) == [nil, .text, .windowTitle])
        // What the name typed as a word finds, the person finds.
        let typed = try await library.search(SearchQuery(text: "Ana"))
        #expect(Set(typed.compactMap(\.frame?.id)).isSubset(of: Set(alone.compactMap(\.frame?.id))))
        #expect(!typed.isEmpty)
        // With words, both are searched: the titled window by the words, the text by the name and the words.
        let harbor = try await library.search(SearchQuery(text: "harbor", people: [ana]))
        #expect(harbor.map(\.frame?.id) == [1, 4])
        #expect(harbor.map(\.nameMatch?.place) == [.windowTitle, .text])
        // When nothing holds every word, the index gives what holds any; of that, what holds
        // the name is theirs: the note, and the window by the title it is read under.
        let lighthouse = try await library.search(SearchQuery(text: "lighthouse", people: [ana]))
        #expect(lighthouse.map(\.frame?.id) == [1, 4])
        #expect(lighthouse.map(\.nameMatch?.place) == [.windowTitle, .text])
        // A window titled with the name in an app the person has no interactions in is not theirs.
        let titled = WindowValue(bundleID: "com.example.notes", applicationName: "App", title: "Ana", url: nil, document: nil, displayID: 1, frame: nil, isFront: true)
        try await library.insert(SpanRecord(
            id: 5, kind: SpanRecord.windowKind, deviceID: device, startDate: date(2500), endDate: date(2600), resolution: 0, identifier: nil,
            value: StateReading.encoded(titled), source: "test"
        ))
        #expect(try await library.windows(titled: ["Ana"], inApplicationsOf: [Self.ana]).map(\.stretch) == [DateInterval(start: date(0), end: date(300))])

        // Once another handle has the name, the name says so and claims neither.
        try await store(Self.sent(to: [Self.ben], names: ["Ana"]), at: 1600, in: library, device: device)
        #expect(try await library.names(of: ana, own: [Self.me]) == [PersonName(name: "Ana", isShared: true)])
        let shared = try await library.search(SearchQuery(text: "harbor", people: [ana]))
        #expect(shared.map(\.nameMatch?.name.isShared) == [true, true])
        // The name of the person's card counts as theirs.
        #expect(try await library.names(of: Self.person(Self.ana, name: "Ana Lima"), own: []).map(\.name) == ["Ana Lima", "Ana"])

        // What the name stands in is said, as for any text found: here text the window held
        // and did not show.
        try await library.insert(SpanRecord(
            id: 6, kind: SpanRecord.windowKind, deviceID: device, startDate: date(2700), endDate: date(2800), resolution: 0, identifier: nil,
            value: StateReading.encoded(value), source: "test"
        ))
        try await library.insert(ChunkRecord(id: 3, relativePath: "3.mov", displayID: 1, width: 10, height: 10, startDate: date(2700)))
        try await library.insert(FrameRecord(id: 6, date: date(2710), chunkID: 3, chunkIndex: 0, windowSpanID: 6))
        try await library.setReading(TextReading(source: .accessibility, passages: [.init(part: .frontWindow, text: "Ana wrote back about the pier")]), forFrame: 6)
        try await library.sealChunk(id: 3, frameCount: 1, byteCount: 1)
        let held = try await library.search(SearchQuery(people: [ana]))
        #expect(held.first { $0.frame?.id == 6 }?.reasons == [.hiddenWindowText])
        #expect(held.first { $0.frame?.id == 4 }?.reasons == [])
    }

    /// Times a search about one person on a copy of a real library, when
    /// `TEST_RUNNER_LIBRARY_COPY_DIRECTORY` names its folder and `TEST_RUNNER_PERSON_HANDLE` a
    /// phone number or address in it, and prints each time. Opening the copy migrates it.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ["LIBRARY_COPY_DIRECTORY", "PERSON_HANDLE"].allSatisfy { ProcessInfo.processInfo.environment[$0] != nil }))
    func aPersonsSearchIsTimedOnARealLibrary() async throws {
        let environment = ProcessInfo.processInfo.environment
        let clock = ContinuousClock()
        func timed<Value: Sendable>(_ name: String, _ work: () async throws -> Value) async throws -> Value {
            let start = clock.now
            let value = try await work()
            print("PersonSearch \(name): \((clock.now - start).formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
            return value
        }
        let library = try await timed("open") { try Library(location: LibraryLocation(directory: URL(fileURLWithPath: environment["LIBRARY_COPY_DIRECTORY"]!))) }
        let person = Self.person(PersonHandle(identifier: environment["PERSON_HANDLE"]!, app: nil))
        for pass in 1...2 {
            let own = try await timed("own handles, pass \(pass)") { try await library.ownHandles() }
            let handles = try await timed("handles") { try await library.personHandles() }
            let interactions = try await timed("interactions") { try await library.interactions(with: person.handles) }
            let stretches = try await timed("stretches") { try await library.stretches(ofInteractionsWith: person.handles, own: own) }
            let names = try await timed("names") { try await library.names(of: person, own: own) }
            let windows = try await timed("titled windows") { try await library.windows(titled: names.map(\.name), inApplicationsOf: person.handles) }
            let alone = try await timed("search, person alone") { try await library.search(SearchQuery(people: [person])) }
            _ = try await timed("search, a word alone") { try await library.search(SearchQuery(text: "meeting")) }
            let words = try await timed("search, person and a word") { try await library.search(SearchQuery(text: "meeting", people: [person])) }
            print("PersonSearch counts: \(own.count) own, \(handles.count) handles, \(interactions.count) interactions, \(stretches.count) stretches, \(names.count) names, \(windows.count) titled windows; alone \(alone.count) results, \(alone.count { $0.nameMatch?.place == .windowTitle }) by title, \(alone.count { $0.nameMatch?.place == .text }) by text; with a word \(words.count), \(words.count { $0.nameMatch?.place == .windowTitle }) by title, \(words.count { $0.nameMatch?.place == .text }) by text")
        }
    }

    /// The people of the interactions stored before the version that keeps them are found
    /// from their values.
    @Test(.timeLimit(.minutes(1))) func interactionsStoredBeforeGetTheirPeople() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PersonSearchTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "importedLeftOutWhilePaused", device: .current)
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
            try Library.migrate(database, at: location, through: "interactionHandles", device: .current)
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

    /// The conversations and the participants of the interactions stored before the version
    /// that keeps them are found from their values, the recipients of what was received among them.
    @Test(.timeLimit(.minutes(1))) func interactionsStoredBeforeGetTheirConversationsAndParticipants() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PersonSearchTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "soundApplications", device: .current)
            try database.run("INSERT INTO device (id, identifier, model) VALUES (9, 'OTHER', 'Test1,1')")
            let insert = "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES ('interaction', 9, ?, ?, ?, 'test')"
            try database.run(insert, date(10), "a", StateReading.encoded(Self.received(from: Self.ana, name: "Ana", contact: "A1:ABPerson")))
            try database.run(insert, date(20), "b", StateReading.encoded(Self.received(from: Self.ana, name: "Ana", others: [Self.ben], group: "Club")))
            try database.run(insert, date(30), "c", StateReading.encoded(Self.received(from: Self.ben, name: "Ben", others: [Self.ana], group: "Club")))
            try database.run(insert, date(40), "d", StateReading.encoded(Self.sent(to: [Self.ben], names: ["Ben"])))
            try database.run(
                "INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source) VALUES ('interaction', 9, ?, ?, 0, 'e', ?, 'test')",
                date(50), date(80), StateReading.encoded(Self.call(with: Self.anaMail, name: "Ana"))
            )
            // Something asked to play has an identifier of a group that is no conversation.
            let played = InteractionValue(type: "INPlayMediaIntent", bundleID: "com.example.player", groupIdentifier: "show", entities: [])
            try database.run(insert, date(60), "f", StateReading.encoded(played))
            try Library.migrate(database, at: location, through: "conversations", device: .current)

            let conversations = { try database.query("SELECT app, identifier, isGroup FROM conversation ORDER BY identifier") { "\($0.text(0)) \($0.text(1)) \($0.bool(2))" } }
            #expect(try conversations() == ["com.apple.mobilesms any;+;chat1 true", "com.apple.mobilesms any;-;+15550001 false"])
            let messages = { try database.query(
                "SELECT event.identifier, conversation.identifier FROM interactionConversation JOIN event ON event.id = eventID JOIN conversation ON conversation.id = conversationID ORDER BY 1"
            ) { "\($0.text(0)) \($0.text(1))" } }
            #expect(try messages() == ["a any;-;+15550001", "b any;+;chat1", "c any;+;chat1"])
            let participants = { try database.query(
                """
                SELECT COALESCE(event.identifier, span.identifier), handle, role, direction, contact, name FROM interactionParticipant
                LEFT JOIN event ON event.id = eventID LEFT JOIN span ON span.id = spanID ORDER BY 1, role DESC, handle
                """
            ) { "\($0.text(0)) \($0.text(1)) \($0.text(2)) \($0.optionalText(3) ?? "-") \($0.optionalText(4) ?? "-") \($0.optionalText(5) ?? "-")" } }
            #expect(try participants() == [
                "a +15550001 sender received A1:ABPerson Ana", "a +15550000 recipient received - Me Myself",
                "b +15550001 sender received - Ana", "b +15550000 recipient received - Me Myself", "b +15550002 recipient received - -",
                "c +15550002 sender received - Ben", "c +15550000 recipient received - Me Myself", "c +15550001 recipient received - -",
                "d +15550002 recipient sent - Ben", "e ana@example.com contact sent - Ana",
            ])
            #expect(try database.query("SELECT name FROM sqlite_master WHERE name LIKE 'interactionHandle%' OR name LIKE '%_interactionHandle'") { $0.text(0) }.isEmpty)
            // What is stored from now on is kept the same way.
            try database.run(insert, date(70), "g", StateReading.encoded(Self.received(from: Self.ben, name: "Ben")))
            #expect(try messages().last == "g any;-;+15550002")
            #expect(try participants().suffix(2) == ["g +15550002 sender received - Ben", "g +15550000 recipient received - Me Myself"])
            // The rows go with their interaction, and a conversation with its last message.
            try database.execute("DELETE FROM event WHERE identifier IN ('b', 'g')")
            #expect(try conversations().count == 2)
            try database.execute("DELETE FROM event WHERE identifier = 'c'")
            #expect(try conversations() == ["com.apple.mobilesms any;-;+15550001 false"])
            #expect(try database.query("SELECT COUNT(*) FROM interactionParticipant") { $0.integer(0) } == [4])
        }
        let library = try Library(location: location)
        #expect(try await library.ownHandles() == [Self.me])
        #expect(try await library.personHandles().map(\.handle) == [Self.anaMail, Self.ben, Self.ana])
    }

    /// The interactions stored before the version that gives each a row of its own get their
    /// rows, with the conversations they had and their labels, each label once; what is
    /// stored from then on is kept the same way, and words beside a person find them by label.
    @Test(.timeLimit(.minutes(1))) func interactionsStoredBeforeGetTheirRowsAndLabels() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PersonSearchTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let insert = "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES ('interaction', 9, ?, ?, ?, 'test')"
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            // The version before the one that gives each interaction its row (43).
            try Library.migrate(database, at: location, through: "textTries", device: .current)
            try database.run("INSERT INTO device (id, identifier, model) VALUES (9, 'OTHER', 'Test1,1')")
            try database.run(insert, date(10), "a", StateReading.encoded(Self.received(from: Self.ana, name: "Ana", contact: "A1:ABPerson")))
            try database.run(insert, date(20), "b", StateReading.encoded(Self.received(from: Self.ana, name: "Ana", others: [Self.ben], group: "Club")))
            try database.run(insert, date(30), "c", StateReading.encoded(Self.received(from: Self.ana, name: "Ana", others: [Self.ben], group: "Club")))
            try database.run(
                "INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source) VALUES ('interaction', 9, ?, ?, 0, 'e', ?, 'test')",
                date(50), date(80), StateReading.encoded(Self.call(with: Self.anaMail, name: "Ana"))
            )
            try Library.migrate(database, at: location, device: .current)

            let rows = { try database.query(
                """
                SELECT COALESCE(event.identifier, span.identifier), conversation.identifier, interaction.labelID FROM interaction
                LEFT JOIN event ON event.id = eventID LEFT JOIN span ON span.id = spanID LEFT JOIN conversation ON conversation.id = conversationID ORDER BY 1
                """
            ) { (row: $0.text(0), conversation: $0.optionalText(1), label: $0.integer(2)) } }
            let migrated = try rows()
            #expect(migrated.map(\.row) == ["a", "b", "c", "e"])
            #expect(migrated.map(\.conversation) == ["any;-;+15550001", "any;+;chat1", "any;+;chat1", nil])
            // The two messages to the club are one label.
            #expect(migrated[1].label == migrated[2].label)
            #expect(Set(migrated.map(\.label)).count == 3)
            #expect(try database.query("SELECT COUNT(*) FROM interactionLabel") { $0.integer(0) } == [3])
            #expect(try database.query("SELECT name FROM sqlite_master WHERE name LIKE 'interactionConversation%'") { $0.text(0) }.isEmpty)
            // What is stored from now on is kept the same way.
            try database.run(insert, date(70), "g", StateReading.encoded(Self.received(from: Self.ben, name: "Ben")))
            #expect(try rows().last.map { [$0.row, $0.conversation] } == ["g", "any;-;+15550002"])
            #expect(try database.query("SELECT COUNT(*) FROM interactionLabel") { $0.integer(0) } == [4])
            // A label and a conversation go with their last interaction.
            try database.execute("DELETE FROM event WHERE identifier IN ('b', 'g')")
            #expect(try database.query("SELECT COUNT(*) FROM interactionLabel") { $0.integer(0) } == [3])
            #expect(try database.query("SELECT COUNT(*) FROM conversation") { $0.integer(0) } == [2])
            try database.execute("DELETE FROM event WHERE identifier = 'c'")
            #expect(try database.query("SELECT COUNT(*) FROM interactionLabel") { $0.integer(0) } == [2])
            #expect(try database.query("SELECT COUNT(*) FROM conversation") { $0.integer(0) } == [1])
        }
        let library = try Library(location: location)
        let named = { (words: [String]) in try await library.interactions(with: [Self.ana, Self.anaMail], naming: words, limit: 10).map(\.date) }
        #expect(try await named(["message"]) == [date(10)])
        #expect(try await named(["call", "an"]) == [date(50)])
        #expect(try await named(["club"]).isEmpty)
    }
}
