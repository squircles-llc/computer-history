import AppKit
import Synchronization
import Testing
@testable import App

/// People are the handles the library recorded, joined only by a card of the user's
/// contacts, and each is shown with what tells it apart.
@MainActor @Suite(.temporaryFolder) struct PeopleDirectoryTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private nonisolated static let phone = PersonHandle(identifier: "+15550001", app: nil)
    private nonisolated static let otherPhone = PersonHandle(identifier: "+15550009", app: nil)
    private nonisolated static let mail = PersonHandle(identifier: "sam@example.com", app: nil)
    private nonisolated static let instagram = PersonHandle(identifier: "1234567", app: "com.burbn.instagram")
    private nonisolated static let duolingo = PersonHandle(identifier: "998877", app: "com.duolingo.duolingomobile")
    private nonisolated static let card = ContactCard(identifier: "C1:ABPerson", name: "Sam Rivera", picture: Data([1, 2, 3]))

    /// A library with messages from five handles, four named alike: two numbers and an
    /// address with the system's contact, an Instagram user and a Duolingo user.
    private func makeLibrary() async throws -> Library {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "PeopleDirectoryTests-\(UUID().uuidString)")))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let messages: [(PersonHandle, String, String, String?, TimeInterval)] = [
            (Self.phone, "Sam Rivera", "com.apple.MobileSMS", "C1:ABPerson", 500),
            (Self.otherPhone, "Sam Rivera", "com.apple.MobileSMS", "C1:ABPerson", 400),
            (Self.mail, "Sam Rivera", "com.apple.MobileSMS", nil, 300),
            (Self.instagram, "Sam Rivera", "com.burbn.instagram", nil, 200),
            (Self.duolingo, "Sam", "com.duolingo.duolingomobile", nil, 100),
        ]
        for (handle, name, app, contact, seconds) in messages {
            var entities = [InteractionValue.Entity(
                role: "senderHandle", type: "PersonHandle", identifier: handle.identifier, name: name,
                handleType: handle.app != nil ? nil : handle.identifier.contains("@") ? "email" : "phone"
            )]
            if let contact { entities.append(InteractionValue.Entity(role: "sender", type: "Person", identifier: contact, name: name)) }
            let value = InteractionValue(type: "INSendMessageIntent", bundleID: app, direction: "received", entities: entities)
            try await library.insert(EventRecord(
                kind: SpanRecord.interactionKind, deviceID: device, date: date(seconds), identifier: UUID().uuidString,
                value: StateReading.encoded(value), source: "test"
            ))
        }
        return library
    }

    /// How many times the contacts were read.
    private final class Reads: Sendable {
        let count = Mutex(0)
    }

    /// Contacts whose one card holds both numbers and the address, and that count their reads.
    private static func contacts(reads: Reads) -> ContactBook {
        ContactBook { handles in
            reads.count.withLock { $0 += 1 }
            return Dictionary(uniqueKeysWithValues: handles.map(\.handle).filter { [phone, otherPhone, mail].contains($0) }.map { ($0, card) })
        }
    }

    @Test(.timeLimit(.minutes(1))) func theHandlesOfOneCardAreOnePerson() async throws {
        let library = try await makeLibrary()
        let people = try await PeopleDirectory(library: library, contacts: Self.contacts(reads: Reads()), mayReadContacts: { true }).people()
        // One row for the card, with all its handles, the latest first; the handles of other
        // apps stay apart though their names are the card's: a name never joins two handles.
        #expect(people.map(\.personHandles) == [[Self.phone, Self.otherPhone, Self.mail], [Self.instagram], [Self.duolingo]])
        #expect(people.map(\.card) == [Self.card, nil, nil])
        #expect(people.map(\.name) == ["Sam Rivera", "Sam Rivera", "Sam"])
        #expect(people[0].lastDate == date(500))
        // A token of the card searches every handle it holds.
        #expect(SearchToken.query(text: "", tokens: [.person(people[0])], isLimitedToMarked: false).handles == [Self.phone, Self.otherPhone, Self.mail])

        // What each row shows under the name, and what each token says.
        let names = ["com.burbn.instagram": "Instagram", "com.duolingo.duolingomobile": "Duolingo"]
        let appName = { (bundleID: String) in names[bundleID] ?? bundleID }
        #expect(people.map { $0.detail(appName: appName) } == ["+1 (555) 000-1 and 2 more", "1234567 · Instagram", "998877 · Duolingo"])
        #expect(people.map { $0.tokenTitle(appName: appName) } == ["Sam Rivera", "Sam Rivera · 1234567 · Instagram", "Sam · 998877 · Duolingo"])
        // The icon of a row without a picture is that of the app of the latest interaction.
        #expect(people.map { $0.handles[0].bundleID } == ["com.apple.MobileSMS", "com.burbn.instagram", "com.duolingo.duolingomobile"])
        #expect(Set(people.map(\.key)).count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func withoutTheContactsEachHandleIsAPersonOfItsOwn() async throws {
        let library = try await makeLibrary()
        let reads = Reads()
        let people = try await PeopleDirectory(library: library, contacts: Self.contacts(reads: reads), mayReadContacts: { false }).people()
        // The contacts are not read, and the contact the system named with two numbers joins nothing.
        #expect(reads.count.withLock { $0 } == 0)
        #expect(people.map(\.personHandles) == [[Self.phone], [Self.otherPhone], [Self.mail], [Self.instagram], [Self.duolingo]])
        #expect(people.allSatisfy { $0.card == nil })
        // Rows named alike say which handle each is.
        #expect(people.map { $0.detail(appName: { $0 }) } == [
            "+1 (555) 000-1", "+1 (555) 000-9", "sam@example.com", "1234567 · com.burbn.instagram", "998877 · com.duolingo.duolingomobile",
        ])
        #expect(people[0].tokenTitle(appName: { $0 }) == "Sam Rivera · +1 (555) 000-1")
    }

    @Test func onlyANumberInTheInternationalFormIsFormatted() {
        #expect(PhoneNumberText.formatted("+15550001234") == "+1 (555) 000-1234")
        // A country is not taken for granted, and a short code or an address stays as given.
        #expect(PhoneNumberText.formatted("5550001234") == nil)
        #expect(PhoneNumberText.formatted("12345") == nil)
        #expect(PhoneNumberText.formatted("a@b.c") == nil)
        #expect(Person.text(of: PersonHandle(identifier: "12345", app: nil), appName: { $0 }) == "12345")
    }

    @Test(.timeLimit(.minutes(1))) func agentsGetEachPersonWithAllTheirHandles() async throws {
        let library = try await makeLibrary()
        let tools = AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: Self.contacts(reads: Reads()), mayReadContacts: { true }),
            semanticIndex: nil, pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: AgentExclusions()
        )
        let people = try #require(try await tools.listPeople()["people"]?.array)
        #expect(people.count == 3)
        #expect(people[0]["contact"]?["identifier"] == "C1:ABPerson")
        #expect(people[0]["name"] == "Sam Rivera")
        #expect(people[0]["handles"]?.array?.compactMap { $0["handle"]?.string } == ["+15550001", "+15550009", "sam@example.com"])
        #expect(people[1]["handles"]?.array?.first?["app"] == "com.burbn.instagram")
        #expect(people[1]["contact"] == nil)
        // Any handle of the card names the whole person in a search.
        let found = await tools.call("search", arguments: ["people": ["sam@example.com"]])
        #expect(found["isError"] != true)

        // A handle known only from an app the user excluded is left out.
        let exclusions = AgentExclusions()
        exclusions.set(["com.burbn.instagram"])
        let excluding = AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }),
            semanticIndex: nil, pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()), exclusions: exclusions
        )
        let left = try #require(try await excluding.listPeople()["people"]?.array)
        #expect(left.count == 4)
        #expect(!left.contains { $0["handles"]?.array?.first?["app"] == "com.burbn.instagram" })
    }

    /// The system's request for the contacts comes once the library holds someone, and only
    /// while the user has not decided.
    @Test(.timeLimit(.minutes(1))) func theContactsAreAskedForOnceThereArePeople() async throws {
        let empty = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "PeopleDirectoryTests-\(UUID().uuidString)")))
        let cases: [(Library, PermissionState, Int)] = [(empty, .notDecided, 0), (try await makeLibrary(), .notDecided, 1), (try await makeLibrary(), .refused, 0)]
        for (library, state, expected) in cases {
            final class Count { var value = 0 }
            let count = Count()
            var system = SystemSources.test()
            let granted = system.permissions.state
            system.permissions.state = {
                if $0 == .contacts { return state }
                return await granted($0)
            }
            system.permissions.ask = { if $0 == .contacts { count.value += 1 } }
            let services = await AppServices(
                preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "PeopleDirectoryTests-\(UUID().uuidString)"))),
                library: library, seeds: try await library.identifierSeeds(), system: system
            )
            await services.askForContactsOnceThereArePeople()
            #expect(count.value == expected)
        }
    }
}
