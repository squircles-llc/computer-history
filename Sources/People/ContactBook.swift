import Contacts
import OSLog

/// The user's contacts, as the app reads them to show people: the card that holds each
/// handle. The app runs with `real`; a test gives its own, so that nothing it makes reads the
/// contacts of the Mac it runs on.
nonisolated struct ContactBook: Sendable {
    /// The card that holds each handle, for the handles that the contacts hold.
    var cards: @Sendable (_ handles: [PersonHandleRecord]) async -> [PersonHandle: ContactCard]

    /// Contacts that hold no one.
    static let empty = ContactBook { _ in [:] }

    /// Each read of the contacts is a call that holds its thread until the contacts service
    /// answers, so the reads wait on a thread of their own, not on the tasks' shared ones
    /// (`QueueTaskExecutor`, "Calls that wait" in `Architecture.md`).
    private static let executor = QueueTaskExecutor(label: "People.ContactBook")

    static let real = ContactBook { handles in
        await withTaskExecutorPreference(executor) { ContactStoreLookup().cards(for: handles) }
    }
}

/// Finds the cards of handles in the user's contacts, by the system's own matching.
///
/// - A phone number or an address is on a card that the contacts find for it
///   (`CNContact.predicateForContacts(matching:)`, `predicateForContacts(matchingEmailAddress:)`),
///   which matches a number however each side writes it.
/// - An app's own identifier is on a card that lists it as a social profile or an instant
///   message address of that app's service, for the services the contacts name.
/// - A handle the contacts find on no card is on the card that the system named with it in
///   an interaction (`PersonHandleRecord.contacts`), when that identifier is a card of these
///   contacts and is the only one that is.
///
/// A handle that two cards hold, by either way, is on neither: which one is the person is
/// not known.
private nonisolated struct ContactStoreLookup {
    private let store = CNContactStore()
    private let logger = Logger(subsystem: "People", category: "ContactBook")
    private var keys: [any CNKeyDescriptor] {
        [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactIdentifierKey as NSString, CNContactThumbnailImageDataKey as NSString]
    }

    /// The services of the contacts' social profiles and instant message addresses, by the
    /// bundle identifier, in lower case, of the app whose identifiers they are.
    private static let services: [String: (profiles: Set<String>, messaging: Set<String>)] = [
        "com.atebits.tweetie2": ([CNSocialProfileServiceTwitter], []),
        "com.facebook.facebook": ([CNSocialProfileServiceFacebook], [CNInstantMessageServiceFacebook]),
        "com.facebook.messenger": ([CNSocialProfileServiceFacebook], [CNInstantMessageServiceFacebook]),
        "com.linkedin.linkedin": ([CNSocialProfileServiceLinkedIn], []),
        "com.sina.weibo": ([CNSocialProfileServiceSinaWeibo], []),
        "com.skype.skype": ([], [CNInstantMessageServiceSkype]),
        "com.tencent.mqq": ([], [CNInstantMessageServiceQQ]),
    ]

    func cards(for handles: [PersonHandleRecord]) -> [PersonHandle: ContactCard] {
        let start = ContinuousClock.now
        var found: [PersonHandle: ContactCard] = [:]
        let profiles = appIdentifiers(of: handles)
        var fromInteractions = 0
        for record in handles {
            var cards = matches(of: record.handle, profiles: profiles)
            if cards.isEmpty, !record.contacts.isEmpty {
                cards = contacts(matching: CNContact.predicateForContacts(withIdentifiers: record.contacts))
                if cards.count == 1 { fromInteractions += 1 }
            }
            if cards.count == 1, let card = cards.first { found[record.handle] = card }
        }
        let elapsed = start.duration(to: .now)
        logger.notice(
            "\(found.count, privacy: .public) of \(handles.count, privacy: .public) handles on a card, \(fromInteractions, privacy: .public) by the contact an interaction named, in \(elapsed, privacy: .public)"
        )
        return found
    }

    /// The cards that hold the handle by its own kind of identifier.
    private func matches(of handle: PersonHandle, profiles: [String: [String: Set<ContactCard>]]) -> Set<ContactCard> {
        if let app = handle.app {
            return profiles[app]?[Self.folded(handle.identifier)] ?? []
        }
        if handle.identifier.contains("@") {
            return contacts(matching: CNContact.predicateForContacts(matchingEmailAddress: handle.identifier))
        }
        return contacts(matching: CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: handle.identifier)))
    }

    private func contacts(matching predicate: NSPredicate) -> Set<ContactCard> {
        do {
            return Set(try store.unifiedContacts(matching: predicate, keysToFetch: keys).map(Self.card))
        } catch {
            logger.error("Could not read the contacts: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// The cards that list each app's own identifiers, by app and identifier, read in one
    /// pass over the contacts, and only when some handle is an app's own.
    private func appIdentifiers(of handles: [PersonHandleRecord]) -> [String: [String: Set<ContactCard>]] {
        let apps = Set(handles.compactMap(\.handle.app)).filter { Self.services[$0] != nil }
        guard !apps.isEmpty else { return [:] }
        var found: [String: [String: Set<ContactCard>]] = [:]
        let request = CNContactFetchRequest(keysToFetch: keys + [CNContactSocialProfilesKey as NSString, CNContactInstantMessageAddressesKey as NSString])
        request.unifyResults = true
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
            logger.error("Could not read the contacts: \(error.localizedDescription, privacy: .public)")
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
