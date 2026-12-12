import Foundation

/// The search of Settings: every pane and row by its title, its other words, its group, its
/// pane and its note, held in memory.
///
/// The method is that of the instant search engines that forgive typing mistakes, with
/// Meilisearch's published defaults. Text is split into words and folded (case, diacritics,
/// width). Every word of the query must match a word of the entry, in any order: exactly,
/// as its beginning, or within a Damerau–Levenshtein distance (optimal string alignment) of
/// one for a word of five letters or more and two for nine or more, the first letter never
/// counted as a mistake. Entries are ordered by fewer mistakes, then by the field matched,
/// then by whole words before beginnings, then as declared.
nonisolated struct SettingsSearchIndex: Sendable {
    struct Entry: Sendable {
        let destination: SettingsDestination
        let title: String
        var keywords: [String] = []
        /// The header of the row's group.
        var group: String?
        /// The name of the pane.
        let page: String
        var note: String?
    }

    struct Result: Sendable, Equatable {
        let destination: SettingsDestination
        let title: String
        /// The parts of the title that the query's words matched.
        let matches: [Range<String.Index>]
        /// Where the row is: its pane and its group. `nil` for a pane itself.
        let context: String?
    }

    /// The fields of an entry, the most telling first.
    private enum Field: Int, CaseIterable {
        case title, keywords, group, page, note
    }

    private struct Word: Sendable {
        let folded: [Character]
        /// Where the word is in the title; `nil` in another field.
        let range: Range<String.Index>?
    }

    private struct Indexed: Sendable {
        let entry: Entry
        /// The words of each field, by the field's rank.
        let fields: [[Word]]
    }

    private let entries: [Indexed]

    init(entries: [Entry]) {
        self.entries = entries.map { entry in
            let other: [String?] = [entry.keywords.joined(separator: " "), entry.group, entry.page, entry.note]
            return Indexed(entry: entry, fields: [Self.words(of: entry.title, ranged: true)] + other.map { Self.words(of: $0 ?? "", ranged: false) })
        }
    }

    var count: Int { entries.count }

    /// Meilisearch's defaults: a word takes one mistake from five letters and two from nine.
    static func mistakesAllowed(in word: Int) -> Int { word >= 9 ? 2 : word >= 5 ? 1 : 0 }

    /// The entries that every word of `query` matches, the best first.
    func results(for query: String, limit: Int = 40) -> [Result] {
        let queryWords = Self.words(of: query, ranged: false).map(\.folded)
        guard !queryWords.isEmpty else { return [] }
        var found: [(rank: (Int, Int, Int, Int), result: Result)] = []
        for (order, indexed) in entries.enumerated() {
            var mistakes = 0, fieldRanks = 0, beginnings = 0
            var matches: [Range<String.Index>] = []
            var matchesAll = true
            for queryWord in queryWords {
                // The best word of the entry for this word of the query.
                var best: (rank: (Int, Int, Int), word: Word, match: Match)?
                for field in Field.allCases {
                    for word in indexed.fields[field.rawValue] {
                        guard let match = Self.match(queryWord, word.folded) else { continue }
                        let rank = (match.mistakes, field.rawValue, match.isWhole ? 0 : 1)
                        if best.map({ rank < $0.rank }) ?? true { best = (rank, word, match) }
                    }
                }
                guard let best else {
                    matchesAll = false
                    break
                }
                mistakes += best.rank.0
                fieldRanks += best.rank.1
                beginnings += best.rank.2
                if let range = best.word.range { matches.append(Self.matched(best.match, in: range, of: indexed.entry.title, letters: queryWord.count)) }
            }
            guard matchesAll else { continue }
            let entry = indexed.entry
            let context = entry.destination.row == nil ? nil : [entry.page, entry.group].compactMap { $0 }.joined(separator: " > ")
            found.append(((mistakes, fieldRanks, beginnings, order), Result(destination: entry.destination, title: entry.title, matches: matches, context: context)))
        }
        return found.sorted { $0.rank < $1.rank }.prefix(limit).map(\.result)
    }

    // MARK: - Words

    /// The words of a text: runs of letters and digits, folded so that case, diacritics and
    /// width make no difference.
    private static func words(of text: String, ranged: Bool) -> [Word] {
        var words: [Word] = []
        var start: String.Index?
        func end(at index: String.Index) {
            guard let from = start else { return }
            let folded = text[from..<index].folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            words.append(Word(folded: Array(folded), range: ranged ? from..<index : nil))
            start = nil
        }
        for index in text.indices {
            let character = text[index]
            if character.isLetter || character.isNumber {
                if start == nil { start = index }
            } else {
                end(at: index)
            }
        }
        end(at: text.endIndex)
        return words
    }

    /// How a word of the query matches a word of an entry.
    struct Match: Equatable {
        var mistakes: Int
        /// Whether the whole word was matched, not only its beginning.
        var isWhole: Bool
    }

    /// Whether `query` is `word`, or its beginning, give or take the mistakes its length allows.
    static func match(_ query: [Character], _ word: [Character]) -> Match? {
        if word.starts(with: query) { return Match(mistakes: 0, isWhole: word.count == query.count) }
        let allowed = mistakesAllowed(in: query.count)
        guard allowed > 0, query.first == word.first else { return nil }
        // The distance from the query to each beginning of the word; the least one counts.
        let candidate = Array(word.prefix(query.count + allowed))
        let distances = distancesToBeginnings(of: candidate, from: query)
        guard let least = distances.min(), least <= allowed else { return nil }
        return Match(mistakes: least, isWhole: word.count <= candidate.count && distances[word.count] == least)
    }

    /// The optimal string alignment distance (insertions, deletions, substitutions and swaps
    /// of two neighbours) from `query` to each beginning of `word`, by the length of the
    /// beginning: the last row of Wagner and Fischer's table.
    static func distancesToBeginnings(of word: [Character], from query: [Character]) -> [Int] {
        var beforePrevious = [Int](repeating: 0, count: word.count + 1)
        var previous = Array(0...word.count)
        guard !query.isEmpty, !word.isEmpty else { return query.isEmpty ? previous : [query.count] }
        var current = previous
        for i in 1...query.count {
            current[0] = i
            for j in 1...word.count {
                let cost = query[i - 1] == word[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, query[i - 1] == word[j - 2], query[i - 2] == word[j - 1] {
                    current[j] = min(current[j], beforePrevious[j - 2] + 1)
                }
            }
            (beforePrevious, previous, current) = (previous, current, beforePrevious)
        }
        return previous
    }

    /// The part of a title's word to mark: as many letters as were typed when the word
    /// begins with them, else the whole word.
    private static func matched(_ match: Match, in range: Range<String.Index>, of title: String, letters: Int) -> Range<String.Index> {
        guard match.mistakes == 0, !match.isWhole, let end = title.index(range.lowerBound, offsetBy: letters, limitedBy: range.upperBound) else { return range }
        return range.lowerBound..<end
    }
}
