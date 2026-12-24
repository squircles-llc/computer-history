import Contacts
import os
import Synchronization

/// The user's contacts, as the app reads them to show people: the card that holds each
/// handle. The app runs with `real`; a test gives its own store, so that nothing it makes
/// reads the contacts of the Mac it runs on.
nonisolated struct ContactBook: Sendable {
    /// The card that holds each handle, for the handles that the contacts hold.
    var cards: @Sendable (_ handles: [PersonHandleRecord]) async -> [PersonHandle: ContactCard]

    /// Contacts that hold no one.
    static let empty = ContactBook { _ in [:] }

    /// The user's contacts, through the system's store.
    static let real = ContactBook(lookup: ContactLookup(store: CNContactStore(), announcements: .default))

    init(cards: @escaping @Sendable (_ handles: [PersonHandleRecord]) async -> [PersonHandle: ContactCard]) {
        self.cards = cards
    }

    init(lookup: ContactLookup) {
        cards = { await lookup.cards(for: $0) }
    }
}

/// The reads of a store of contacts that the app makes: `CNContactStore`, or a test's own.
nonisolated protocol ContactStoreReading: Sendable {
    func unifiedContacts(matching predicate: NSPredicate, keysToFetch keys: [any CNKeyDescriptor]) throws -> [CNContact]
    func enumerateContacts(with request: CNContactFetchRequest, usingBlock block: (CNContact, UnsafeMutablePointer<ObjCBool>) -> Void) throws
}

extension CNContactStore: @retroactive @unchecked Sendable, ContactStoreReading {}

/// Finds the cards of handles in the user's contacts, by the system's own matching, and
/// keeps what it found in memory for as long as the app runs, until the contacts change.
///
/// - A phone number or an address is on the card that the contacts find for it
///   (`CNContact.predicateForContacts(matching:)`, `predicateForContacts(matchingEmailAddress:)`),
///   which matches a number however each side writes it. The contacts have no public
///   question for several numbers or addresses at once, so each is asked once.
/// - An app's own identifier is on the cards that list it as a user name of that app's
///   service, among their social profiles and messaging addresses, read in one pass over
///   the contacts when some handle is of such an app.
/// - A handle that the contacts find on no card is on the card
///   that the system named with it in an interaction (`PersonHandleRecord.contacts`), when
///   that identifier is a card of these contacts, or one unified into it, and the only
///   one that is. Every such identifier is asked in one question.
///
/// A handle that two cards hold is on neither: which one is the person is not known.
///
/// What a read asks for is every key the app reads and every key that the store's own
/// steps read (`keys`): asking for less makes the store raise an exception inside the read
/// and answer it with an error ("A property was not requested when contact was fetched").
nonisolated final class ContactLookup: Sendable {
    /// What a read found, and what it cost.
    struct Report: Sendable, Equatable {
        var fetches = 0
        var failures = 0
    }

    private let store: any ContactStoreReading
    private let logger = Logger(subsystem: "People", category: "ContactBook")

    /// What the contacts list for a handle, independent of any interaction.
    private enum Listing: Sendable {
        case unlisted, one(ContactCard), ambiguous

        init(_ cards: Set<ContactCard>) {
            guard let card = cards.first else {
                self = .unlisted
                return
            }
            self = cards.count == 1 ? .one(card) : .ambiguous
        }
    }

    /// What was found since the contacts last changed, held in memory only.
    private final class Memory: Sendable {
        /// Direct matches only. The same handle can have different interactions on each read.
        let listings = Mutex<[PersonHandle: Listing]>([:])
        /// The stored contact identifiers asked about, with the card each is, if any.
        let identifiers = Mutex<[String: ContactCard?]>([:])
    }

    private let cache = OSAllocatedUnfairLock(initialState: Memory())
    private let reports = Mutex(Report())
    private let announcements: NotificationCenter
    /// Read only to remove it, when the lookup goes.
    nonisolated(unsafe) private let observer: any NSObjectProtocol

    /// Each read of the contacts is a call that holds its thread until the contacts service
    /// answers, so the reads wait on a thread of their own, not on the tasks' shared ones
    /// (`QueueTaskExecutor`, "Calls that wait" in `Architecture.md`). One read at a time, so
    /// that two lists of people asked for at once ask the store once.
    private static let executor = QueueTaskExecutor(label: "People.ContactBook")

    /// - Parameter announcements: Where the system says that the contacts changed
    ///   (`CNContactStoreDidChange`).
    init(store: any ContactStoreReading, announcements: NotificationCenter) {
        self.store = store
        self.announcements = announcements
        observer = announcements.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: nil) { [cache] _ in
            // A read already in progress can finish only in its own cache.
            cache.withLock { $0 = Memory() }
        }
    }

    deinit {
        announcements.removeObserver(observer)
    }

    /// What every read so far cost.
    var report: Report { reports.withLock { $0 } }

    func cards(for handles: [PersonHandleRecord]) async -> [PersonHandle: ContactCard] {
        await withTaskExecutorPreference(Self.executor) { find(handles) }
    }

    /// The keys of every read: those of the name as the contacts write it, the identifier
    /// and small picture the app shows, and those the store's own steps read: the phone
    /// numbers and addresses that a question by number or address is checked against, and
    /// those of the step that adds the pictures people share in Messages
    /// (`CNContactStoreContactsFetchResultSharedAvatarDecorator`, looked up by name).
    /// The descriptors are immutable once made, so the one list is shared by every read.
    nonisolated(unsafe) static let keys: [any CNKeyDescriptor] = {
        var keys: [any CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactIdentifierKey as NSString,
            CNContactThumbnailImageDataKey as NSString, CNContactImageDataAvailableKey as NSString,
            CNContactPhoneNumbersKey as NSString, CNContactEmailAddressesKey as NSString,
        ]
        let selector = NSSelectorFromString("descriptorForRequiredKeys")
        if let decorator = NSClassFromString("CNContactStoreContactsFetchResultSharedAvatarDecorator") as AnyObject?,
           decorator.responds(to: selector), let descriptor = decorator.perform(selector)?.takeUnretainedValue() as? any CNKeyDescriptor {
            keys.append(descriptor)
        } else {
            Logger(subsystem: "People", category: "ContactBook").fault(
                "+[CNContactStoreContactsFetchResultSharedAvatarDecorator descriptorForRequiredKeys] is missing: the contacts log that keys are missing at every read."
            )
        }
        return keys
    }()

    private func find(_ handles: [PersonHandleRecord]) -> [PersonHandle: ContactCard] {
        let start = ContinuousClock.now
        var report = Report()
        let memory = cache.withLock { $0 }
        let unknown = memory.listings.withLock { known in handles.filter { known[$0.handle] == nil } }
        // By its own kind of identifier: an app's by the service's user names, a number or
        // an address by one question each.
        var listed: [PersonHandle: Listing] = [:]
        let profiles = appIdentifiers(of: unknown, into: &report)
        for record in unknown {
            if let app = record.handle.app {
                listed[record.handle] = Listing(profiles[app]?[Self.folded(record.handle.identifier)] ?? [])
                continue
            }
            let identifier = record.handle.identifier
            let predicate = identifier.contains("@")
                ? CNContact.predicateForContacts(matchingEmailAddress: identifier)
                : CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: identifier))
            listed[record.handle] = Listing(Set(read(predicate, into: &report).map(Self.card)))
        }
        // Only the interactions visible in this request can supply a fallback. An ambiguous
        // listing rules it out even when an interaction names just one of those cards.
        var all: [PersonHandle: ContactCard] = [:]
        var unlisted: [PersonHandleRecord] = []
        memory.listings.withLock { known in
            // A failed read must be tried again on the next request.
            if report.failures == 0 { known.merge(listed) { _, new in new } }
            for record in handles {
                switch listed[record.handle] ?? known[record.handle] {
                case .one(let card): all[record.handle] = card
                case .unlisted where !record.contacts.isEmpty: unlisted.append(record)
                default: break
                }
            }
        }
        // Ask once for all newly named contacts, even on handles already looked up.
        let named = Set(unlisted.flatMap(\.contacts))
        let asked = memory.identifiers.withLock { known in named.filter { known[$0] == nil } }
        if !asked.isEmpty {
            let failures = report.failures
            let contacts = read(CNContact.predicateForContacts(withIdentifiers: Array(asked)), into: &report)
            let found = Dictionary(uniqueKeysWithValues: asked.map { identifier in
                (identifier, contacts.first { $0.identifier == identifier || $0.isUnifiedWithContact(withIdentifier: identifier) }.map(Self.card))
            })
            if report.failures == failures { memory.identifiers.withLock { $0.merge(found) { _, new in new } } }
        }
        let identifiers = memory.identifiers.withLock { $0 }
        for record in unlisted {
            let cards = Set(record.contacts.compactMap { identifiers[$0] ?? nil })
            if cards.count == 1 { all[record.handle] = cards.first }
        }
        reports.withLock { total in
            total.fetches += report.fetches
            total.failures += report.failures
        }
        if report.fetches > 0 {
            logger.notice(
                "\(all.count, privacy: .public) of \(handles.count, privacy: .public) handles on a card; \(unknown.count, privacy: .public) new handles and \(asked.count, privacy: .public) new contact identifiers in \(report.fetches, privacy: .public) reads, \(report.failures, privacy: .public) failed, in \(start.duration(to: .now), privacy: .public)"
            )
        }
        return all
    }

    /// Logs only the kind of the failure: its description may name what was looked up.
    private func logFailure(_ error: any Error) {
        let failure = error as NSError
        logger.error("Could not read the contacts: \(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
    }

    private func read(_ predicate: NSPredicate, into report: inout Report) -> [CNContact] {
        report.fetches += 1
        do {
            return try store.unifiedContacts(matching: predicate, keysToFetch: Self.keys)
        } catch {
            report.failures += 1
            logFailure(error)
            return []
        }
    }

    /// The services whose user names the contacts can list, by the bundle identifier of the
    /// app of each: their social profile services and messaging services.
    private static let services: [String: (profiles: Set<String>, messaging: Set<String>)] = [
        "com.atebits.tweetie2": ([CNSocialProfileServiceTwitter], []),
        "com.facebook.facebook": ([CNSocialProfileServiceFacebook], [CNInstantMessageServiceFacebook]),
        "com.facebook.messenger": ([CNSocialProfileServiceFacebook], [CNInstantMessageServiceFacebook]),
        "com.linkedin.linkedin": ([CNSocialProfileServiceLinkedIn], []),
        "com.sina.weibo": ([CNSocialProfileServiceSinaWeibo], []),
        "com.skype.skype": ([], [CNInstantMessageServiceSkype]),
        "com.tencent.mqq": ([], [CNInstantMessageServiceQQ]),
    ]

    /// The cards that list each app's own identifiers, by app and identifier, read in one
    /// pass over the contacts, and only when some handle is of an app in `services`.
    private func appIdentifiers(of handles: [PersonHandleRecord], into report: inout Report) -> [String: [String: Set<ContactCard>]] {
        let apps = Set(handles.compactMap(\.handle.app)).filter { Self.services[$0] != nil }
        guard !apps.isEmpty else { return [:] }
        var found: [String: [String: Set<ContactCard>]] = [:]
        let request = CNContactFetchRequest(keysToFetch: Self.keys + [CNContactSocialProfilesKey as NSString, CNContactInstantMessageAddressesKey as NSString])
        request.unifyResults = true
        report.fetches += 1
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                for app in apps {
                    guard let services = Self.services[app] else { continue }
                    let names = contact.socialProfiles.filter { services.profiles.contains($0.value.service) }.map(\.value.username)
                        + contact.instantMessageAddresses.filter { services.messaging.contains($0.value.service) }.map(\.value.username)
                    for name in names where !name.isEmpty {
                        found[app, default: [:]][Self.folded(name), default: []].insert(Self.card(contact))
                    }
                }
            }
        } catch {
            report.failures += 1
            logFailure(error)
        }
        return found
    }

    /// A user name as two are compared: without case or the "@" some services write before it.
    private static func folded(_ name: String) -> String {
        String(name.drop { $0 == "@" }).lowercased()
    }

    private static func card(_ contact: CNContact) -> ContactCard {
        let name = CNContactFormatter.string(from: contact, style: .fullName)
        return ContactCard(identifier: contact.identifier, name: name?.isEmpty == false ? name : nil, picture: contact.thumbnailImageData)
    }
}
