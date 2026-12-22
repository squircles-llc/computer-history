import Foundation

/// One state that holds at the moment a source is read: its kind, what it is about, and
/// its values. Two readings are the same state when all three agree, and the text they
/// hold; a change in any of them ends one span and begins another.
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
    /// The text the state holds, for the state of a window's text. The library stores it
    /// with the span and names it in the span's value.
    var text: TextReading?
    /// The picture the state shows, for what plays. The library keeps it once and the value
    /// names it.
    var artwork: Artwork?
    /// The way the state was read, when a source has more than one; it becomes the span's
    /// source. `nil` for the log's own reading.
    var method: String?
    /// The displays on which a window is the one in front. It says which window a picture of
    /// a display is of, and is no part of the state: it is not stored, and a change in it
    /// begins no span.
    var frontDisplays: Set<UInt32> = []

    init<Value: Encodable>(
        kind: String, identifier: String? = nil, value: Value, began: Date? = nil, bundleID: String? = nil, text: TextReading? = nil,
        artwork: Artwork? = nil, method: String? = nil
    ) {
        self.kind = kind
        self.identifier = identifier
        self.value = Self.encoded(value)
        self.began = began
        self.bundleID = bundleID
        self.text = text
        self.artwork = artwork
        self.method = method
    }

    init(kind: String, identifier: String? = nil, began: Date? = nil) {
        self.init(kind: kind, identifier: identifier, value: [String: String](), began: began)
    }

    static func == (first: StateReading, second: StateReading) -> Bool {
        first.kind == second.kind && first.identifier == second.identifier && first.value == second.value && first.text == second.text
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
