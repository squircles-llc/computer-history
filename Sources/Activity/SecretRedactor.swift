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
