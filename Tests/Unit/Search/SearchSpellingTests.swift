import Testing
@testable import App

/// Candidate order is independent of the spellings installed on the Mac.
struct SearchSpellingTests {
    @Test func allCorrectionsThenOneWordAtATimeInOrder() async throws {
        let spelling = SearchSpelling { word in
            switch word {
            case "bleu": return .init(correction: "blue", guesses: ["blew", "blur"])
            case "whals": return .init(correction: "whales", guesses: ["wheels", "walls"])
            case "nde": return .init(guesses: ["end"])
            case "at": return nil
            default:
                Issue.record("Asked to check \(word)")
                return nil
            }
        }
        let query = SearchQuery(text: "bleu whals at nde")
        let changes = try await spelling.changes(in: query)
        var checked: [[String]] = []
        let selected = SearchSpelling.firstCorrection(of: query, changes: changes) { terms in
            checked.append(terms)
            return false
        }
        #expect(selected == query)
        #expect(checked.map { $0.joined(separator: " ") } == [
            "blue whales at nde",
            "blue whals at nde", "blew whals at nde", "blur whals at nde",
            "bleu whales at nde", "bleu wheels at nde", "bleu walls at nde",
            "bleu whals at end",
        ])
        let first = SearchSpelling.firstCorrection(of: query, changes: changes) { _ in true }
        #expect(first.text == "blue whales at nde")
        let guess = SearchSpelling.firstCorrection(of: query, changes: changes) { $0.contains("blew") || $0.contains("wheels") }
        #expect(guess.text == "blew whals at nde")
    }

    @Test func onlyLetterWordsChangeAndSeparatorsAndFiltersStay() async throws {
        let spelling = SearchSpelling { word in
            #expect(word == "boks")
            return .init(correction: "books")
        }
        let query = SearchQuery(
            text: "💡  boks\tA12  raw-output  2026  boks\n...", bundleIDs: ["reader"], hosts: ["books.example"], isLimitedToMarked: true,
            people: [SearchPerson(handles: [], name: "Boks")]
        )
        let changes = try await spelling.changes(in: query)
        #expect(changes.count == 2)
        let corrected = SearchSpelling.firstCorrection(of: query, changes: changes) { _ in true }
        var expected = query
        expected.text = "💡  books\tA12  raw-output  2026  books\n..."
        #expect(corrected == expected)
    }
}
