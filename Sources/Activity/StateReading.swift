import Foundation

/// One state that holds at the moment a source is read: its kind, what it is about, and
/// its values. Two readings are the same state when all three agree; a change in any of
/// them ends one span and begins another.
nonisolated struct StateReading: Sendable, Hashable {
    var kind: String
    /// The system's identifier of what the state is about, when it has one.
    var identifier: String?
    /// The values, as a JSON object with sorted keys.
    var value: String
    /// When the state began, where the source knows that better than the time of the read.
    var began: Date?
    /// The app the state is about, for leaving out apps the user has excluded.
    var bundleID: String?

    init<Value: Encodable>(kind: String, identifier: String? = nil, value: Value, began: Date? = nil, bundleID: String? = nil) {
        self.kind = kind
        self.identifier = identifier
        self.value = Self.encoded(value)
        self.began = began
        self.bundleID = bundleID
    }

    init(kind: String, identifier: String? = nil, began: Date? = nil) {
        self.init(kind: kind, identifier: identifier, value: [String: String](), began: began)
    }

    static func == (first: StateReading, second: StateReading) -> Bool {
        first.kind == second.kind && first.identifier == second.identifier && first.value == second.value
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(identifier)
        hasher.combine(value)
    }

    /// Values are written with sorted keys, so equal values are equal text.
    static func encoded<Value: Encodable>(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
