import Contacts
import Foundation
import Synchronization
import Testing
@testable import App

/// The app's reads of the contacts, against a store that answers as the system's does: it
/// refuses a read that lacks a key its own steps need, with the system's error. So a read
/// that passes here is one that logs no exception on the Mac.
@Suite(.temporaryFolder) struct ContactLookupTests {
    /// A store of contacts held in memory that counts its reads.
    private final class Store: ContactStoreReading {
        /// Never changed once made.
        nonisolated(unsafe) let contacts: [CNContact]
        private let counts = Mutex((reads: 0, refused: 0))
        private let onRead: @Sendable (Int) -> Void

        init(_ contacts: [CNContact], onRead: @escaping @Sendable (Int) -> Void = { _ in }) {
            self.contacts = contacts
            self.onRead = onRead
        }

        var reads: Int { counts.withLock { $0.reads } }
        var refused: Int { counts.withLock { $0.refused } }

        func unifiedContacts(matching predicate: NSPredicate, keysToFetch keys: [any CNKeyDescriptor]) throws -> [CNContact] {
            let read = counts.withLock { counts in
                counts.reads += 1
                return counts.reads
            }
            defer { onRead(read) }
            let description = predicate.description
            // What the system's store reads besides what the app reads: the numbers or
            // addresses a question is checked against.
            var needed: [String] = []
            if description.contains("CNPhoneNumberContactPredicate") { needed.append(CNContactPhoneNumbersKey) }
            if description.contains("CNEmailAddressContactPredicate") { needed.append(CNContactEmailAddressesKey) }
            try check(keys, needing: needed)
            if description.contains("CNPhoneNumberContactPredicate"), let number = Self.value(after: "stringValue=", in: description) {
                return contacts.filter { $0.phoneNumbers.contains { $0.value.stringValue == number } }
            }
            if description.contains("CNEmailAddressContactPredicate") {
                return contacts.filter { contact in contact.emailAddresses.contains { description.contains("\"\($0.value)\"") } }
            }
            return contacts.filter { description.contains("\"\($0.identifier)\"") || description.contains("    \($0.identifier)\n") }
        }

        func enumerateContacts(with request: CNContactFetchRequest, usingBlock block: (CNContact, UnsafeMutablePointer<ObjCBool>) -> Void) throws {
            counts.withLock { $0.reads += 1 }
            try check(request.keysToFetch, needing: [CNContactSocialProfilesKey, CNContactInstantMessageAddressesKey])
            var stop = ObjCBool(false)
            for contact in contacts where !stop.boolValue { block(contact, &stop) }
        }

        /// Refuses a read that lacks a key that the app or the store's own steps read: the
        /// name, identifier and picture the app shows, the keys of the step that adds the
        /// pictures people share in Messages, and those `needed` by the read.
        private func check(_ keys: [any CNKeyDescriptor], needing needed: [String]) throws {
            let asked = keys.map { $0 as AnyObject }
            let hasAll = ([CNContactIdentifierKey, CNContactThumbnailImageDataKey] + needed).allSatisfy { key in asked.contains { ($0 as? String) == key } }
                && asked.contains { $0.isEqual(CNContactFormatter.descriptorForRequiredKeys(for: .fullName)) }
                && asked.contains { $0.isEqual(Self.sharedPictureKeys) }
            guard hasAll else {
                counts.withLock { $0.refused += 1 }
                throw NSError(domain: CNErrorDomain, code: CNError.Code.dataAccessError.rawValue)
            }
        }

        /// The keys of the system's step that adds the pictures people share in Messages.
        nonisolated(unsafe) static let sharedPictureKeys: AnyObject? = {
            let selector = NSSelectorFromString("descriptorForRequiredKeys")
            return (NSClassFromString("CNContactStoreContactsFetchResultSharedAvatarDecorator") as AnyObject?)?.perform(selector)?.takeUnretainedValue()
        }()

        private static func value(after marker: String, in text: String) -> String? {
            guard let start = text.range(of: marker)?.upperBound else { return nil }
            return String(text[start...].prefix { $0 != "," })
        }
    }

    private static func contact(_ given: String, phones: [String] = [], emails: [String] = [], skype: String? = nil) -> CNContact {
        let contact = CNMutableContact()
        contact.givenName = given
        if let skype { contact.instantMessageAddresses = [CNLabeledValue(label: nil, value: CNInstantMessageAddress(username: skype, service: CNInstantMessageServiceSkype))] }
        contact.phoneNumbers = phones.map { CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: $0)) }
        contact.emailAddresses = emails.map { CNLabeledValue(label: CNLabelHome, value: $0 as NSString) }
        return contact.copy() as! CNContact
    }

    private static func record(_ identifier: String, app: String? = nil, contacts: [String] = []) -> PersonHandleRecord {
        PersonHandleRecord(handle: PersonHandle(identifier: identifier, app: app), name: nil, lastDate: Date(), bundleID: nil, contacts: contacts)
    }

    @Test func onlyCurrentContactIdentifiersCanSupplyAFallback() async {
        let lee = Self.contact("Lee")
        let sam = Self.contact("Sam")
        let store = Store([lee, sam])
        let lookup = ContactLookup(store: store, announcements: NotificationCenter())
        let number = "+15550002"
        let named = Self.record(number, contacts: [lee.identifier])
        let unnamed = Self.record(number)
        let cold = ContactLookup(store: Store([lee, sam]), announcements: NotificationCenter())
        #expect(await lookup.cards(for: [named])[named.handle]?.identifier == lee.identifier)
        let visible = await lookup.cards(for: [unnamed])
        #expect(visible.isEmpty)
        #expect(await cold.cards(for: [unnamed]) == visible)
        #expect(await cold.cards(for: [named])[named.handle]?.identifier == lee.identifier)
        #expect(store.reads == 2)

        let missing = "GONE:ABPerson"
        let changed = Self.record(number, contacts: [missing, sam.identifier])
        #expect(await lookup.cards(for: [changed])[changed.handle]?.identifier == sam.identifier)
        #expect(store.reads == 3)
        #expect(await lookup.cards(for: [Self.record(number, contacts: [missing])]).isEmpty)
        #expect(await lookup.cards(for: [Self.record(number, contacts: [lee.identifier, sam.identifier])]).isEmpty)
        #expect(await lookup.cards(for: [named])[named.handle]?.identifier == lee.identifier)
        #expect(store.reads == 3)
    }

    @Test(arguments: [1, 2]) func aChangeDuringEitherReadInvalidatesBothResults(changeAt: Int) async {
        let lee = Self.contact("Lee")
        let announcements = NotificationCenter()
        let store = Store([lee]) { read in
            if read == changeAt { announcements.post(name: .CNContactStoreDidChange, object: nil) }
        }
        let lookup = ContactLookup(store: store, announcements: announcements)
        let record = Self.record("+15550002", contacts: [lee.identifier])
        for expectedReads in [2, 4, 4] {
            #expect(await lookup.cards(for: [record])[record.handle]?.identifier == lee.identifier)
            #expect(store.reads == expectedReads)
        }
    }

    @Test func aListedHandleNeverUsesAFallback() async {
        let lee = Self.contact("Lee", phones: ["+15550002", "+15550003"])
        let sam = Self.contact("Sam", phones: ["+15550003"])
        let store = Store([lee, sam])
        let lookup = ContactLookup(store: store, announcements: NotificationCenter())
        for contacts in [[], [sam.identifier]] {
            let one = Self.record("+15550002", contacts: contacts)
            let shared = Self.record("+15550003", contacts: contacts)
            let cards = await lookup.cards(for: [one, shared])
            #expect(cards[one.handle]?.identifier == lee.identifier)
            #expect(cards[shared.handle] == nil)
        }
        #expect(store.reads == 2)
    }

    @Test func excludingTheOnlyInteractionThatNamedACardLeavesTheHandleVisible() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "ContactLookupTests-\(UUID().uuidString)")))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let lee = Self.contact("Lee")
        let number = "+15550002"
        for (index, app) in ["com.example.other", "com.example.chat"].enumerated() {
            var entities = [InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: number, handleType: "phone")]
            if index == 1 { entities.append(InteractionValue.Entity(role: "sender", type: "Person", identifier: lee.identifier)) }
            let value = InteractionValue(type: "INSendMessageIntent", bundleID: app, direction: "received", entities: entities)
            try await library.insert(EventRecord(
                kind: SpanRecord.interactionKind, deviceID: device, date: Date(timeIntervalSinceReferenceDate: Double(index)),
                identifier: UUID().uuidString, value: StateReading.encoded(value), source: "test"
            ))
        }
        let store = Store([lee])
        let lookup = ContactLookup(store: store, announcements: NotificationCenter())
        let directory = PeopleDirectory(library: library, contacts: ContactBook(lookup: lookup), mayReadContacts: { true })
        let excluded = ExcludedApps(["com.example.chat"], counterparts: { _ in [] })
        #expect(try await directory.people().first?.card?.identifier == lee.identifier)
        let visible = try await Library.$hiddenApps.withValue(excluded) { try await directory.people() }
        #expect(visible.count == 1)
        #expect(visible.first?.personHandles == [PersonHandle(identifier: number, app: nil)])
        #expect(visible.first?.card == nil)
        #expect(try await directory.people().first?.card?.identifier == lee.identifier)
        #expect(store.reads == 2)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func everyReadAsksForEveryKeyAndIsMadeOnce() async throws {
        try #require(Store.sharedPictureKeys != nil, "The system's step that adds shared pictures is missing: the reads log that keys are missing.")
        let sam = Self.contact("Sam", phones: ["+15550001", "+15550009"], emails: ["sam@example.com"])
        let lee = Self.contact("Lee", skype: "@Lee.Example")
        let store = Store([sam, lee])
        let announcements = NotificationCenter()
        let lookup = ContactLookup(store: store, announcements: announcements)
        let handles = [
            Self.record("+15550001"), Self.record("+15550009"), Self.record("sam@example.com"),
            // On no card by its number, on Lee's by the contact the system named with it.
            Self.record("+15550002", contacts: [lee.identifier]),
            // An app's own identifier, with the contact the system named, and with a contact
            // that is not in these contacts.
            Self.record("998877", app: "com.example.chat", contacts: [lee.identifier]),
            Self.record("112233", app: "com.example.chat", contacts: ["GONE:ABPerson"]),
            // An app's own identifier that the contacts list as a user name of its service.
            Self.record("lee.example", app: "com.skype.skype"),
        ]

        // The keys of the app's first reads, which the system's store refused.
        #expect(throws: (any Error).self) {
            try store.unifiedContacts(matching: CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: "+15550001")), keysToFetch: [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactIdentifierKey as NSString, CNContactThumbnailImageDataKey as NSString,
            ])
        }
        #expect(store.refused == 1)

        // One read for each number and address, one for every contact the system named, and
        // one pass over the contacts for the services' user names.
        let cards = await lookup.cards(for: handles)
        #expect(store.refused == 1)
        #expect(lookup.report == ContactLookup.Report(fetches: 6, failures: 0))
        #expect(cards[PersonHandle(identifier: "+15550001", app: nil)]?.identifier == sam.identifier)
        #expect(cards[PersonHandle(identifier: "sam@example.com", app: nil)]?.name == "Sam")
        #expect(cards[PersonHandle(identifier: "+15550002", app: nil)]?.identifier == lee.identifier)
        #expect(cards[PersonHandle(identifier: "998877", app: "com.example.chat")]?.identifier == lee.identifier)
        #expect(cards[PersonHandle(identifier: "112233", app: "com.example.chat")] == nil)
        #expect(cards[PersonHandle(identifier: "lee.example", app: "com.skype.skype")]?.identifier == lee.identifier)
        #expect(cards.count == 6)

        // Each list of people asked for afterwards, as at each opening of search, reads nothing;
        // a handle the library gained since is the only one asked about.
        #expect(await lookup.cards(for: handles) == cards)
        #expect(lookup.report.fetches == 6)
        _ = await lookup.cards(for: handles + [Self.record("+15550003")])
        #expect(lookup.report.fetches == 7)

        // When the contacts change, everything is asked again.
        announcements.post(name: .CNContactStoreDidChange, object: nil)
        #expect(await lookup.cards(for: handles) == cards)
        #expect(lookup.report == ContactLookup.Report(fetches: 13, failures: 0))
        #expect(store.refused == 1)
    }

    /// A person list made through the app's own path reads the contacts once however often
    /// it is asked for, as the search field asks at each opening.
    @Test(.timeLimit(.minutes(1))) func theSearchFieldsListsOfPeopleReadTheContactsOnce() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "ContactLookupTests-\(UUID().uuidString)")))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        for (index, number) in ["+15550001", "+15550009", "+15550004"].enumerated() {
            let value = InteractionValue(
                type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received",
                entities: [InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: number, name: "Sam", handleType: "phone")]
            )
            try await library.insert(EventRecord(
                kind: SpanRecord.interactionKind, deviceID: device, date: Date(timeIntervalSinceReferenceDate: Double(index)),
                identifier: UUID().uuidString, value: StateReading.encoded(value), source: "test"
            ))
        }
        let store = Store([Self.contact("Sam", phones: ["+15550001", "+15550009"])])
        let lookup = ContactLookup(store: store, announcements: NotificationCenter())
        let people = PeopleDirectory(library: library, contacts: ContactBook(lookup: lookup), mayReadContacts: { true })
        for _ in 0..<5 {
            #expect(try await people.people().map(\.personHandles.count) == [1, 2])
        }
        #expect(lookup.report == ContactLookup.Report(fetches: 3, failures: 0))
        #expect(store.refused == 0)
        try await library.close()
    }
}
