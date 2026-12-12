import Foundation

/// The search of Settings: every pane and row by its title, its other words, its group, its
/// pane and its note, held in memory.
///
/// The method is that of the instant search engines that forgive typing mistakes, with
/// Meilisearch's published defaults. Text is split into words by the system's word breaking
/// for the language of the interface, so a language written without spaces splits too, and
/// folded by that language's rules (compatibility forms, case, width, diacritics). Every
/// word of the query must match a word of the entry, in any order: exactly, as its
/// beginning, or within a Damerau–Levenshtein distance (optimal string alignment) of one
/// for a word of five characters or more and two for nine or more, the first character
/// never counted as a mistake. A character is what a reader takes for one, whatever it is
/// made of. A word of Chinese or Japanese is seldom five characters long, so it matches
/// exactly or as a beginning. Where words are written without a space between them, the
/// system may split what is typed so far otherwise than it splits the whole text; what is
/// typed without a space then also matches as the beginning of the text from the start of
/// any word. Entries are ordered by fewer mistakes, then by the field matched, then by
/// whole words before beginnings, then as declared.
nonisolated struct SettingsSearchIndex: Sendable {
    struct Entry: Sendable {
        let destination: SettingsDestination
        let title: String
        var keywords: [String] = []
        /// The header of the row's group.
        var group: String?
        /// The name of the pane.
        let page: String
        /// What else is said of the row: a longer label, its note, its group's footer.
        var note: String?

        /// Where the row is, the outermost part first: its pane, then its group when the
        /// group has a name. Empty for a pane itself.
        var place: [String] { destination.row == nil ? [] : [page] + (group.map { [$0] } ?? []) }
    }

    struct Result: Sendable, Equatable {
        let destination: SettingsDestination
        let title: String
        /// The parts of the title that the query's words matched.
        let matches: [Range<String.Index>]
        /// Where the row is, the outermost part first: its pane, then its group when the
        /// group has a name. Empty for a pane itself.
        let place: [String]
    }

    /// The fields of an entry, the most telling first.
    private enum Field: Int, CaseIterable {
        case title, keywords, group, page, note
    }

    private struct Word: Sendable {
        let folded: [Character]
        /// Where the word begins in the title, and for each folded character where the
        /// character it came from ends: folding can make two characters of one. `nil` in
        /// another field.
        let source: (start: String.Index, ends: [String.Index])?
        /// Whether the next word of the field follows with nothing between them.
        var joinsNext = false
        var joinsPrevious = false
    }

    private struct Indexed: Sendable {
        let entry: Entry
        /// The words of each field, by the field's rank.
        let fields: [[Word]]
    }

    private let entries: [Indexed]
    /// The language of the entries, whose rules split and fold them and the query.
    private let locale: Locale

    init(entries: [Entry], locale: Locale) {
        self.locale = locale
        self.entries = entries.map { entry in
            let other: [String?] = [entry.keywords.joined(separator: "\n"), entry.group, entry.page, entry.note]
            return Indexed(
                entry: entry,
                fields: [Self.words(of: entry.title, locale: locale, ranged: true)] + other.map { Self.words(of: $0 ?? "", locale: locale, ranged: false) }
            )
        }
    }

    var count: Int { entries.count }

    /// Meilisearch's defaults: a word takes one mistake from five letters and two from nine.
    static func mistakesAllowed(in word: Int) -> Int { word >= 9 ? 2 : word >= 5 ? 1 : 0 }

    /// The entries that every word of `query` matches, the best first.
    func results(for query: String, limit: Int = 40) -> [Result] {
        // What was typed without a space, as the words the system splits it into.
        var runs: [[[Character]]] = []
        for word in Self.words(of: query, locale: locale, ranged: false) {
            if runs.last != nil, word.joinsPrevious { runs[runs.count - 1].append(word.folded) } else { runs.append([word.folded]) }
        }
        guard !runs.isEmpty else { return [] }
        var found: [(rank: (Int, Int, Int, Int), result: Result)] = []
        for (order, indexed) in entries.enumerated() {
            var rank = (mistakes: 0, fields: 0, beginnings: 0)
            var matches: [Range<String.Index>] = []
            var matchesAll = true
            for run in runs {
                var ofRun: [(rank: (Int, Int, Int), range: Range<String.Index>?)] = []
                for queryWord in run {
                    guard let best = Self.best(queryWord, in: indexed) else { break }
                    ofRun.append(best)
                }
                if ofRun.count < run.count {
                    guard run.count > 1, let whole = Self.beginning(Array(run.joined()), in: indexed) else {
                        matchesAll = false
                        break
                    }
                    ofRun = [whole]
                }
                for match in ofRun {
                    rank.mistakes += match.rank.0
                    rank.fields += match.rank.1
                    rank.beginnings += match.rank.2
                    if let range = match.range { matches.append(range) }
                }
            }
            guard matchesAll else { continue }
            let entry = indexed.entry
            found.append(((rank.mistakes, rank.fields, rank.beginnings, order), Result(destination: entry.destination, title: entry.title, matches: matches, place: entry.place)))
        }
        return found.sorted { $0.rank < $1.rank }.prefix(limit).map(\.result)
    }

    /// The best word of the entry for a word of the query: its rank, and what it marks in the title.
    private static func best(_ queryWord: [Character], in indexed: Indexed) -> (rank: (Int, Int, Int), range: Range<String.Index>?)? {
        var best: (rank: (Int, Int, Int), range: Range<String.Index>?)?
        for field in Field.allCases {
            for word in indexed.fields[field.rawValue] {
                guard let match = match(queryWord, word.folded) else { continue }
                let rank = (match.mistakes, field.rawValue, match.isWhole ? 0 : 1)
                if best.map({ rank < $0.rank }) ?? true { best = (rank, word.source.map { matched(match, in: $0, characters: queryWord.count) }) }
            }
        }
        return best
    }

    /// The first field in which `typed` is the beginning of the text from the start of a
    /// word, through the words that follow it with nothing between them.
    private static func beginning(_ typed: [Character], in indexed: Indexed) -> (rank: (Int, Int, Int), range: Range<String.Index>?)? {
        for field in Field.allCases {
            let words = indexed.fields[field.rawValue]
            for start in words.indices {
                var text = words[start].folded
                var ends = words[start].source?.ends ?? []
                var last = start
                while text.count < typed.count, words[last].joinsNext, last + 1 < words.count {
                    last += 1
                    text += words[last].folded
                    ends += words[last].source?.ends ?? []
                }
                guard text.starts(with: typed) else { continue }
                let range = words[start].source.map { $0.start..<ends[typed.count - 1] }
                return ((0, field.rawValue, text.count == typed.count ? 0 : 1), range)
            }
        }
        return nil
    }

    // MARK: - Words

    /// The words of a text by the system's word breaking for `locale`, each folded.
    private static func words(of text: String, locale: Locale, ranged: Bool) -> [Word] {
        guard !text.isEmpty else { return [] }
        let string = text as NSString
        guard let tokenizer = CFStringTokenizerCreate(nil, string, CFRange(location: 0, length: string.length), kCFStringTokenizerUnitWord, locale as CFLocale) else { return [] }
        var words: [Word] = []
        var end = -1
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let joins = token.location == end
            end = token.location + token.length
            guard let range = Range(NSRange(location: token.location, length: token.length), in: text) else { continue }
            var folded: [Character] = []
            var ends: [String.Index] = []
            var index = range.lowerBound
            while index < range.upperBound {
                let next = text.index(after: index)
                for character in fold(text[index..<next], locale: locale) {
                    folded.append(character)
                    ends.append(next)
                }
                index = next
            }
            guard !folded.isEmpty else { continue }
            if joins, !words.isEmpty { words[words.count - 1].joinsNext = true }
            words.append(Word(folded: folded, source: ranged ? (range.lowerBound, ends) : nil, joinsPrevious: joins && !words.isEmpty))
        }
        return words
    }

    /// A text without what makes no difference to a search: compatibility forms (a ligature,
    /// a half-width letter), case and width by the rules of `locale`, then diacritics. Case
    /// goes first, so that a capital whose small letter differs by language (the Turkish
    /// dotted and dotless i) becomes that language's letter before its marks are dropped.
    static func fold(_ text: some StringProtocol, locale: Locale) -> String {
        text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: locale)
            .folding(options: .diacriticInsensitive, locale: locale)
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

    /// The part of a title's word to mark: the characters that the typed ones came from
    /// when the word begins with them, else the whole word.
    private static func matched(_ match: Match, in source: (start: String.Index, ends: [String.Index]), characters: Int) -> Range<String.Index> {
        let whole = source.start..<(source.ends.last ?? source.start)
        guard match.mistakes == 0, !match.isWhole, characters <= source.ends.count else { return whole }
        return source.start..<source.ends[characters - 1]
    }
}
