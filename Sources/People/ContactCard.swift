import Foundation

/// A card in the user's contacts, as the app shows a person by it. Nothing of it is stored:
/// it is read from the contacts and held in memory until they change (`ContactLookup`).
nonisolated struct ContactCard: Sendable, Hashable {
    /// The contacts' own identifier of the card.
    let identifier: String
    /// The card's name as the user's contacts write a name; `nil` for a card without one.
    let name: String?
    /// The card's small picture, as the contacts keep it; `nil` for a card without one.
    let picture: Data?
}
