import Foundation

/// Splits text into the token identifiers the reranking model was trained on.
///
/// The model's tokenizer is byte-level byte-pair encoding: the text is put in Unicode's
/// composed form (NFC), split into pieces by the pattern its file gives (words, numbers one
/// digit at a time, runs of punctuation, runs of white space), each piece's UTF-8 bytes are
/// a token each, and the tokens of each piece are joined by the merges (`BytePairMerges`).
/// The file names its special tokens, which stand for themselves only where they are asked
/// for (`encode(_:specialTokens:)`).
nonisolated struct RerankerTokenizer: Sendable {
    private let byteTokens: [Int32]
    private let merges: BytePairMerges
    private let pattern: NSRegularExpression
    private let specialTokens: [String: Int32]

    private struct File: Decodable {
        struct Normalizer: Decodable {
            let type: String
        }
        struct PreTokenizer: Decodable {
            struct Pattern: Decodable {
                let Regex: String?
            }
            let type: String
            let pattern: Pattern?
            let pretokenizers: [PreTokenizer]?
        }
        struct Model: Decodable {
            let type: String
            let vocab: [String: Int32]
            let merges: [[String]]
        }
        struct AddedToken: Decodable {
            let id: Int32
            let content: String
        }
        let normalizer: Normalizer?
        let pre_tokenizer: PreTokenizer
        let model: Model
        let added_tokens: [AddedToken]
    }

    /// The tokenizer's file is not of the kind this reads.
    struct UnsupportedFile: Error {}

    init(contentsOf url: URL) throws {
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url, options: .mappedIfSafe))
        // What is read here is what the file says: NFC, then a split by a pattern, then
        // bytes, then the merges. A file that asks for something else is refused.
        let steps = file.pre_tokenizer.pretokenizers ?? [file.pre_tokenizer]
        guard file.normalizer?.type == "NFC", file.model.type == "BPE", steps.map(\.type) == ["Split", "ByteLevel"],
              let pattern = steps[0].pattern?.Regex
        else { throw UnsupportedFile() }
        self.pattern = try NSRegularExpression(pattern: pattern)
        let characters = Self.byteCharacters
        byteTokens = try (0..<256).map { byte in
            guard let token = file.model.vocab[String(characters[byte])] else { throw UnsupportedFile() }
            return token
        }
        merges = BytePairMerges(pairs: file.model.merges, vocabulary: file.model.vocab)
        specialTokens = Dictionary(file.added_tokens.map { ($0.content, $0.id) }) { first, _ in first }
    }

    /// The token of a special token's text, such as `<|im_start|>`.
    func specialToken(_ content: String) -> Int32? {
        specialTokens[content]
    }

    /// The tokens of `text`. With `specialTokens`, the texts of the special tokens stand for
    /// those tokens wherever they occur; without, they are text like any other, so that what
    /// was read on a screen can never stand for one.
    func encode(_ text: String, specialTokens: Bool = false) -> [Int32] {
        guard specialTokens else { return encodeText(text) }
        var tokens: [Int32] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            // The special token that starts first, the longest of those that start there.
            let next = self.specialTokens.keys.compactMap { content in rest.range(of: content).map { (content, $0) } }
                .min { $0.1.lowerBound != $1.1.lowerBound ? $0.1.lowerBound < $1.1.lowerBound : $0.0.count > $1.0.count }
            guard let (content, range) = next else { break }
            tokens += encodeText(String(rest[..<range.lowerBound]))
            tokens.append(self.specialTokens[content]!)
            rest = rest[range.upperBound...]
        }
        return tokens + encodeText(String(rest))
    }

    /// Encodes plain text, stopping once more than `limit` tokens have been produced so long
    /// documents past an input budget need not be tokenized in full.
    func encode(_ text: String, limit: Int) -> [Int32] {
        encodeText(text, limit: limit)
    }

    private func encodeText(_ text: String, limit: Int? = nil) -> [Int32] {
        let text = text.precomposedStringWithCanonicalMapping as NSString
        var tokens: [Int32] = []
        tokens.reserveCapacity(limit.map { min(text.length, max(0, $0) + 16) } ?? text.length)
        // What lies between two matches is a piece too, as the file's split keeps it.
        var end = 0
        func add(_ range: NSRange) {
            guard range.length > 0 else { return }
            tokens += merges.apply(to: text.substring(with: range).utf8.map { byteTokens[Int($0)] })
        }
        pattern.enumerateMatches(in: text as String, range: NSRange(location: 0, length: text.length)) { match, _, stop in
            guard let match else { return }
            add(NSRange(location: end, length: match.range.location - end))
            if let limit, tokens.count > limit {
                stop.pointee = true
                return
            }
            add(match.range)
            end = match.range.location + match.range.length
            if let limit, tokens.count > limit {
                stop.pointee = true
            }
        }
        if limit.map({ tokens.count <= $0 }) ?? true {
            add(NSRange(location: end, length: text.length - end))
        }
        return tokens
    }

    /// The character that stands for each byte in the vocabulary: the printable bytes of
    /// Latin-1 stand for themselves, and the others for the characters from U+0100 on, in
    /// order (the byte-level mapping of GPT-2's tokenizer).
    private static let byteCharacters: [Character] = {
        let printable = Array(0x21...0x7E) + Array(0xA1...0xAC) + Array(0xAE...0xFF)
        var characters = [Character](repeating: " ", count: 256)
        var next = 0x100
        for byte in 0..<256 {
            let value: Int
            if printable.contains(byte) {
                value = byte
            } else {
                value = next
                next += 1
            }
            characters[byte] = Character(Unicode.Scalar(UInt32(value))!)
        }
        return characters
    }()
}
