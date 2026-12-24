import AppKit

/// The spell checker used by the panel and by agents. Only the free text of a
/// query is checked. The library decides whether a spelling is worth searching.
nonisolated struct SearchSpelling: Sendable {
    /// What the checker offers for a word it flagged, in its own order.
    struct Suggestions: Sendable {
        var correction: String?
        var guesses: [String] = []
    }

    let check: @Sendable (String) async -> Suggestions?

    static let none = SearchSpelling { _ in nil }

    static var real: SearchSpelling {
        let document = SpellDocument()
        return SearchSpelling { await document.check($0) }
    }

    /// Calls into the spelling service can wait. Keep them off the interface
    /// and the cooperative pool, with one document for the life of the checker.
    private actor SpellDocument {
        private nonisolated let queue = DispatchSerialQueue(label: "Search.Spelling")
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
        private var tag: Int?

        isolated deinit {
            if let tag { NSSpellChecker.shared.closeSpellDocument(withTag: tag) }
        }

        func check(_ word: String) -> Suggestions? {
            let checker = NSSpellChecker.shared
            let tag = self.tag ?? NSSpellChecker.uniqueSpellDocumentTag()
            self.tag = tag
            let language = checker.language()
            let range = checker.checkSpelling(
                of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: tag, wordCount: nil
            )
            guard range.location == 0, range.length == word.utf16.count else { return nil }
            return Suggestions(
                correction: checker.correction(forWordRange: range, in: word, language: language, inSpellDocumentWithTag: tag),
                guesses: checker.guesses(forWordRange: range, in: word, language: language, inSpellDocumentWithTag: tag) ?? []
            )
        }
    }

    /// A spelling change keeps all the separators as typed, even around
    /// punctuation and names that the checker was never asked about.
    struct Change: Sendable {
        let range: Range<String.Index>
        let suggestions: Suggestions
    }

    func changes(in query: SearchQuery) async throws -> [Change] {
        var changes: [Change] = []
        for word in query.words where word.allSatisfy(\.isLetter) {
            try Task.checkCancellation()
            if let suggestions = await check(String(word)) {
                changes.append(Change(range: word.startIndex..<word.endIndex, suggestions: suggestions))
            }
        }
        return changes
    }

    /// Try all automatic corrections together, then each word on its own
    /// against the original query. A guess never builds on an earlier guess.
    static func firstCorrection(
        of query: SearchQuery, changes: [Change], held: ([String]) throws -> Bool
    ) rethrows -> SearchQuery {
        var candidate = query
        var text = ""
        var start = query.text.startIndex
        for change in changes {
            guard let correction = change.suggestions.correction, !correction.isEmpty else { continue }
            text += query.text[start..<change.range.lowerBound]
            text += correction
            start = change.range.upperBound
        }
        text += query.text[start...]
        candidate.text = text
        if text != query.text, try held(candidate.terms) { return candidate }

        for change in changes {
            let suggestions = change.suggestions
            for word in [suggestions.correction].compactMap({ $0 }) + suggestions.guesses where !word.isEmpty {
                candidate.text = query.text.replacingCharacters(in: change.range, with: word)
                if candidate.text != query.text, candidate.text != text, try held(candidate.terms) { return candidate }
            }
        }
        return query
    }
}
