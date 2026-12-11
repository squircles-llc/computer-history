import Foundation

/// The languages text recognition is told to expect, from the languages the user prefers.
///
/// Vision detects the language of each line by itself and reads it with the model of that
/// language, whatever this list holds, so text in a language the user does not prefer is
/// read too. The list decides one thing: a line that mixes two scripts is read with the
/// model of the language that comes first. The models for Chinese and for Japanese read
/// Latin letters as well, so with one of them first a line of English that holds a Chinese
/// phrase is read whole, where the model for English reads the phrase as Latin letters; and
/// the model for Korean, first, reads more of the Korean inside such a line. Apple's guide
/// to text recognition says the same of Chinese: its languages go first in the list.
nonisolated enum RecognitionLanguages {
    /// The scripts whose languages go before the others: Han, the two of Japanese and Korean.
    private static let leadingScripts: Set<Locale.Script> = [.hanSimplified, .hanTraditional, .japanese, .korean]

    /// The languages of `supported` that the user prefers, in the user's order, with the first
    /// of them that is written in Chinese characters, kana or hangul moved to the front.
    /// - Parameters:
    ///   - preferred: The user's languages, most preferred first, as the system names them
    ///     (`en-US`, `zh-Hans-US`).
    ///   - supported: The languages the reader has a model for.
    static func ordered(preferred: [String], supported: [Locale.Language]) -> [Locale.Language] {
        var languages: [Locale.Language] = []
        for identifier in preferred {
            guard let language = match(Locale.Language(identifier: identifier), in: supported), !languages.contains(language) else { continue }
            languages.append(language)
        }
        if let lead = languages.firstIndex(where: { script(of: $0).map(leadingScripts.contains) ?? false }) {
            languages.insert(languages.remove(at: lead), at: 0)
        }
        return languages
    }

    /// The supported language that reads `language`: the same language in the same script, of
    /// the same region where there is one, else of any region.
    private static func match(_ language: Locale.Language, in supported: [Locale.Language]) -> Locale.Language? {
        let candidates = supported.filter { $0.languageCode == language.languageCode && script(of: $0) == script(of: language) }
        return candidates.first { $0.region == language.region } ?? candidates.first
    }

    /// The script a language is written in, also where its identifier leaves it out (`en-US`).
    private static func script(of language: Locale.Language) -> Locale.Script? {
        language.script ?? Locale.Language(identifier: language.maximalIdentifier).script
    }
}
