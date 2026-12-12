import Foundation

/// Someone the user had interactions with: one handle the system gave for them, or every
/// handle that one card of the user's contacts holds. Handles are never joined by their
/// names, which two people can share, and without a card each handle is a person of its own.
nonisolated struct Person: Sendable, Hashable {
    /// The handles, the most recently used first.
    let handles: [PersonHandleRecord]
    /// The card that holds the handles; `nil` when the user's contacts hold none of them or
    /// the app may not read the contacts.
    let card: ContactCard?

    /// What tells one person from another: the card, or the handle when there is none.
    var key: String {
        if let card { return "card:\(card.identifier)" }
        return "handle:\(handles[0].handle.app ?? ""):\(handles[0].handle.identifier)"
    }

    /// The card's name, else the name the system gave with the most recently used handle
    /// that had one.
    var name: String? { card?.name ?? handles.lazy.compactMap(\.name).first }

    /// The latest interaction with them.
    var lastDate: Date { handles[0].lastDate }

    /// The handles alone, for a search about the person.
    var personHandles: [PersonHandle] { handles.map(\.handle) }

    /// The name, or the most recently used handle when there is no name.
    func title(appName: (String) -> String) -> String {
        name ?? Self.text(of: handles[0].handle, appName: appName)
    }

    /// What tells this person apart where only their name would not: the most recently used
    /// handle, with the app when it is the app's own, and how many others the card holds, as
    /// Mail writes a list of addresses ("and 2 more").
    func detail(appName: (String) -> String) -> String {
        let first = Self.text(of: handles[0].handle, appName: appName)
        return handles.count > 1
            ? String(localized: "\(first) and \(handles.count - 1) more", comment: "Under a person's name: their most recent phone number, address or user name, and how many more their contact card holds.")
            : first
    }

    /// The words of a token: the name of a card, or a name with what tells this handle
    /// apart, since the token is all that shows of it once chosen.
    func tokenTitle(appName: (String) -> String) -> String {
        guard card == nil, let name else { return title(appName: appName) }
        return LocalizedText.facts([name, Self.text(of: handles[0].handle, appName: appName)])
    }

    /// A handle as it is shown: a phone number in the international format, otherwise as the
    /// system gave it, with the app's name when it is the app's own identifier.
    static func text(of handle: PersonHandle, appName: (String) -> String) -> String {
        let shown = PhoneNumberText.formatted(handle.identifier) ?? handle.identifier
        return handle.app.map { LocalizedText.facts([shown, appName($0)]) } ?? shown
    }

    /// The people of the handles: the handles of one card together, each other handle alone,
    /// the most recent first.
    /// - Parameter cards: The card that holds each handle, for those the contacts hold.
    static func people(of records: [PersonHandleRecord], cards: [PersonHandle: ContactCard]) -> [Person] {
        var byCard: [String: [PersonHandleRecord]] = [:]
        var people: [(records: [PersonHandleRecord], card: ContactCard?)] = []
        for record in records {
            if let card = cards[record.handle] {
                if byCard[card.identifier] == nil { people.append(([], card)) }
                byCard[card.identifier, default: []].append(record)
            } else {
                people.append(([record], nil))
            }
        }
        return people.map { person in
            let handles = person.card.flatMap { byCard[$0.identifier] } ?? person.records
            return Person(handles: handles.sorted { $0.lastDate != $1.lastDate ? $0.lastDate > $1.lastDate : $0.handle < $1.handle }, card: person.card)
        }
        .sorted { $0.lastDate != $1.lastDate ? $0.lastDate > $1.lastDate : $0.handles[0].handle < $1.handles[0].handle }
    }
}
