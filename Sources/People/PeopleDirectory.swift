import Foundation

/// The people the user had interactions with: the handles the library recorded, joined by
/// the user's contacts when the app may read them (`Person.people(of:cards:)`). Nothing
/// read from the contacts is stored; they are read each time people are asked for.
nonisolated struct PeopleDirectory: Sendable {
    let library: Library
    let contacts: ContactBook
    /// Whether the app may read the contacts, as the permission monitor last heard.
    let mayReadContacts: @Sendable () -> Bool

    /// The people, the most recent first.
    /// - Parameter excluded: Apps whose interactions say nothing of anyone, as when they
    ///   were never recorded (`Library.personHandles(excluding:)`).
    func people(excluding excluded: ExcludedApps = .none) async throws -> [Person] {
        let handles = try await library.personHandles(excluding: excluded)
        let cards = mayReadContacts() && !handles.isEmpty ? await contacts.cards(handles) : [:]
        return Person.people(of: handles, cards: cards)
    }
}
