import NaturalLanguage

/// What was said in a window of sound: the text, and when its words were said.
nonisolated struct Transcript: Sendable, Equatable {
    /// One word of the text and when it was said, in seconds from the window's start.
    struct Word: Sendable, Equatable {
        let text: String
        let start: Double
        let end: Double
    }

    /// One sentence of the text and when it was said: from the start of its first timed
    /// word to the end of its last, in seconds from the window's start. `nil` when none of
    /// its words was timed.
    struct Sentence: Sendable, Equatable {
        let text: String
        let time: ClosedRange<Double>?
    }

    let text: String
    /// The words the model timed, in the order of the text. A word that is only punctuation
    /// has no time.
    let words: [Word]
    /// How sure the model was of the text: the mean of the log-probabilities it gave the
    /// pieces it wrote, the end of the text among them. 0 is certain.
    let averageLogProbability: Float

    /// The decoder ran out of output slots before it finished this window.
    let reachedTokenLimit: Bool

    init(text: String, words: [Word], averageLogProbability: Float = 0, reachedTokenLimit: Bool = false) {
        self.text = text
        self.words = words
        self.averageLogProbability = averageLogProbability
        self.reachedTokenLimit = reachedTokenLimit
    }

    /// The sentences of the text, as the system's sentence tokenizer finds them, each with the
    /// time of its words.
    var sentences: [Sentence] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let ranges = tokenizer.tokens(for: text.startIndex..<text.endIndex)
        var times = [ClosedRange<Double>?](repeating: nil, count: ranges.count)
        // Each word is found in the text after the one before it, and belongs to the sentence
        // it starts in.
        var cursor = text.startIndex
        var sentence = 0
        for word in words {
            guard let found = text.range(of: word.text, range: cursor..<text.endIndex) else { continue }
            cursor = found.upperBound
            while sentence < ranges.count - 1, found.lowerBound >= ranges[sentence].upperBound { sentence += 1 }
            guard sentence < ranges.count else { break }
            let time = min(word.start, word.end)...max(word.start, word.end)
            times[sentence] = times[sentence].map { min($0.lowerBound, time.lowerBound)...max($0.upperBound, time.upperBound) } ?? time
        }
        return zip(ranges, times).compactMap { range, time in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            return sentence.isEmpty ? nil : Sentence(text: sentence, time: time)
        }
    }
}
