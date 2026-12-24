import Foundation

/// Shortens the long texts and lists of a record in an answer, such as a window's title, a
/// text that was copied or the files copied at once, and says beside them what is given and
/// how to read on. What is shorter stays whole.
nonisolated enum LongTexts {
    /// Where the rest of a shortened text is. An answer never leaves it at an ellipsis.
    enum Rest {
        /// `moment` gives the same text from any place on, by the record's own link.
        case link
        /// The same, by the link in the record's `moment`.
        case picture
        /// The same, by the record's time: an event has no link.
        case time
        /// The rest is in another answer, where the same place in the text would not be
        /// reached by the same number. The sentence says where.
        case elsewhere(String)
        /// No tool gives more.
        case nowhere
    }

    /// The least that is left of a list, in items.
    private static let least = 10
    /// A text of no more characters is always whole: it can be a word that means something
    /// only so, such as the button of a click.
    private static let short = 200
    /// How much is given of a text in a list that is itself read on: as long as a path can be.
    /// The place asked for is one in the list, so the text could not be read on from it.
    private static let leastInList = 1_024
    /// What says which record it is, when and of what: a part of it would say something else.
    private static let kept: Set<String> = [
        "link", "moment", "kind", "time", "start", "end", "first", "last", "bundleID", "identifier", "identifierScope", "identifierMeaning",
        "hardwareIdentifier", "syncIdentifier", "source", "track", "device", "frame", "handle",
    ]

    /// A record with at most `limit` characters of each text, and items of each list. What is
    /// longer than `start` begins there; what is shorter begins at its own start.
    static func shortened(_ record: JSONValue, from start: Int = 0, to limit: Int, rest: Rest) -> JSONValue {
        var parts: [Part] = []
        guard case .object(var fields) = shortened(record, at: "", from: start, to: limit, parts: &parts), !parts.isEmpty else { return record }
        fields["cut"] = .string(note(on: parts, rest: rest))
        return .object(fields)
    }

    /// A record whose longest texts are shortened, all to the same length, until it takes no
    /// more than `room` bytes.
    static func shortened(_ record: JSONValue, toFit room: Int, rest: Rest) -> JSONValue {
        fitted(to: room) { shortened(record, from: $0.lowerBound, to: $0.count, rest: rest) }
    }

    /// The most of a record that takes no more than `room` bytes.
    /// - Parameter part: The record with this part of its long texts.
    static func fitted(to room: Int, _ part: (Range<Int>) -> JSONValue) -> JSONValue {
        var result = part(0..<AgentTools.textBudget)
        // A text of more characters than there are bytes does not fit.
        var limit = min(AgentTools.textBudget, room)
        while result.encoded().count > room, limit > least {
            limit = max(least, limit * 3 / 4)
            result = part(0..<limit)
        }
        return result
    }

    /// The length of the longest text or list of a record that can be shortened.
    static func longest(in value: JSONValue) -> Int {
        switch value {
        case .string(let text): text.utf8.count > short ? text.count : 0
        case .array(let items): max(items.count, items.map(longest).max() ?? 0)
        case .object(let fields): fields.filter { !kept.contains($0.key) }.values.map(longest).max() ?? 0
        default: 0
        }
    }

    /// The part to give of something `count` long.
    static func part(of count: Int, from start: Int, to limit: Int) -> Range<Int> {
        let first = count > start ? start : 0
        return first..<min(count, first + limit)
    }

    /// Which part of a text or a list is given.
    private struct Part {
        let name: String
        let unit: String
        let range: Range<Int>
        let count: Int
    }

    private static func shortened(_ value: JSONValue, at name: String, from start: Int, to limit: Int, parts: inout [Part]) -> JSONValue {
        switch value {
        case .string(let text):
            // Counting characters reads the whole text; most are short in bytes already.
            guard text.utf8.count > short else { return value }
            let count = text.count
            let range = part(of: count, from: start, to: max(limit, short))
            guard count > short, range != 0..<count else { return value }
            parts.append(Part(name: name, unit: "characters", range: range, count: count))
            return .string(String(text.dropFirst(range.lowerBound).prefix(range.count)) + (range.upperBound < count ? "…" : ""))
        case .array(let items):
            let range = part(of: items.count, from: start, to: limit)
            let isWhole = range == 0..<items.count
            if !isWhole { parts.append(Part(name: name, unit: "items", range: range, count: items.count)) }
            return .array(range.map { index in
                shortened(items[index], at: "\(name)[\(index)]", from: isWhole ? start : 0, to: isWhole ? limit : max(limit, leastInList), parts: &parts)
            })
        case .object(let fields):
            var result = fields
            // In the order of the names, so that the note is the same each time.
            for (key, value) in fields.sorted(by: { $0.key < $1.key }) where !kept.contains(key) {
                result[key] = shortened(value, at: name.isEmpty ? key : "\(name).\(key)", from: start, to: limit, parts: &parts)
            }
            return .object(result)
        default: return value
        }
    }

    private static func note(on parts: [Part], rest: Rest) -> String {
        let canBeReadOn = switch rest {
        case .link, .picture, .time: true
        case .elsewhere, .nowhere: false
        }
        // Each says its own place to go on from: they can end at different ones.
        let given = parts.map { part in
            let next = canBeReadOn && part.range.upperBound < part.count ? ", the next with textFrom \(part.range.upperBound)" : ""
            return "\(part.name) (\(part.unit) \(part.range.lowerBound + 1) to \(part.range.upperBound) of \(part.count)\(next))"
        }.joined(separator: "; ")
        let said = "Not whole here: \(given)."
        guard parts.contains(where: { $0.range.upperBound < $0.count }) else { return said }
        return switch rest {
        case .link: "\(said) To read on, give this link to moment."
        case .picture: "\(said) To read on, give this moment link to moment."
        case .time: "\(said) To read on, give this time to moment as link."
        case .elsewhere(let place): "\(said) \(place)"
        case .nowhere: "\(said) No tool gives more."
        }
    }
}
