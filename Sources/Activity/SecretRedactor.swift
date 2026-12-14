import Foundation

/// Replaces text that looks like a secret with a marker before it is stored: card
/// numbers, private keys, and the tokens that services hand out.
nonisolated enum SecretRedactor {
    static let marker = "[redacted]"

    /// Tokens that say what they are by how they begin.
    // A regular expression is not marked as safe to share, though matching does not change it.
    private nonisolated(unsafe) static let prefixedToken = try! Regex(
        #"\b(?:sk-|pk-|ghp_|gho_|ghu_|ghs_|github_pat_|xox[abprs]-|AKIA|ASIA|AIza|glpat-|npm_|eyJ)[A-Za-z0-9_\-\.=/+]{16,}"#
    )
    private nonisolated(unsafe) static let privateKey = try! Regex(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)"#)
    /// A long run without spaces that mixes letters and digits, as generated secrets do.
    private nonisolated(unsafe) static let longToken = try! Regex(#"\b[A-Za-z0-9_\-+/=]{32,}\b"#)
    private nonisolated(unsafe) static let digitRun = try! Regex(#"\b(?:\d[ \-]?){12,18}\d\b"#)

    static func redact(_ text: String) -> String {
        var text = text.replacing(privateKey, with: marker).replacing(prefixedToken, with: marker)
        text = text.replacing(longToken) { match in
            let token = text[match.range]
            let hasDigit = token.contains(where: \.isNumber), hasLetter = token.contains(where: \.isLetter)
            let hasUpper = token.contains(where: \.isUppercase), hasLower = token.contains(where: \.isLowercase)
            // Words joined by dashes or a path are long too; a secret mixes kinds of characters.
            return hasDigit && hasLetter && (hasUpper && hasLower || !token.contains("-") && !token.contains("/")) ? marker[...] : token
        }
        return text.replacing(digitRun) { match in
            let digits = text[match.range].filter(\.isNumber)
            return isCardNumber(digits) ? marker[...] : text[match.range]
        }
    }

    /// As many characters at the end of a cut text are left out first. A card number with
    /// its separators is shorter, and so is the least of a token that names what it is.
    static let cutMargin = 64

    /// The same for a text that was cut at its end, where the start of a secret may stand
    /// that is no longer whole, and so is not found. Before anything is replaced, the end
    /// of the text is left out as far as a secret that reached the cut can go:
    ///
    /// 1. the last `cutMargin` characters;
    /// 2. then the word that this leaves at the end, back to the whitespace before it: a
    ///    token has no whitespace in it, and one that reached the cut can be of any length;
    /// 3. then the digits, dashes and whitespace at the end, which can be the groups of a
    ///    card number that is no longer whole; and when a digit or a dash was taken from
    ///    the end of a word, that word too, and so on.
    ///
    /// What is left ends with a whole word that whitespace followed, so no token and no
    /// card number goes on beyond it. A private key that begins in it has its whole first
    /// line there, and is replaced to the end of the text. The result is a start of what
    /// the whole text would give.
    static func redactCut(_ text: String) -> String {
        var kept = text.dropLast(cutMargin)
        func dropWord() {
            kept = kept[..<(kept.lastIndex(where: \.isWhitespace).map(kept.index(after:)) ?? kept.startIndex)]
        }
        dropWord()
        while true {
            // The digits and their separators at the end. The one taken last stood next
            // to what is left: a digit or a dash there was a part of the word before it.
            var isWordCut = false
            while let character = kept.last, character.isWhitespace || character.isNumber || character == "-" {
                isWordCut = !character.isWhitespace
                kept.removeLast()
            }
            guard isWordCut, !kept.isEmpty else { break }
            dropWord()
        }
        return redact(String(kept))
    }

    /// The check that card numbers satisfy (Luhn).
    private static func isCardNumber(_ digits: String) -> Bool {
        var sum = 0
        for (index, character) in digits.reversed().enumerated() {
            guard var digit = character.wholeNumberValue else { return false }
            if index % 2 == 1 {
                digit *= 2
                if digit > 9 { digit -= 9 }
            }
            sum += digit
        }
        return sum % 10 == 0 && digits.contains { $0 != "0" }
    }
}
