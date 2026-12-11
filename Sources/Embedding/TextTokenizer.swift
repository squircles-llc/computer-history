import Foundation

/// Splits text into the token identifiers the embedding model was trained on.
///
/// The model's tokenizer is byte-pair encoding over the whole text: a space becomes "▁",
/// every character starts as a token of its own (or as its UTF-8 bytes when the
/// vocabulary lacks it), and the tokens are joined by the merges (`BytePairMerges`). The
/// vocabulary and merges are read from the `tokenizer.json` that ships with the model.
nonisolated struct TextTokenizer: Sendable {
    static let paddingToken: Int32 = 0
    static let endToken: Int32 = 1
    static let beginningToken: Int32 = 2

    private let scalarTokens: [UInt32: Int32]
    private let byteTokens: [Int32]
    private let unknownToken: Int32
    private let merges: BytePairMerges

    private struct File: Decodable {
        struct Model: Decodable {
            let vocab: [String: Int32]
            let merges: [[String]]
            let unk_token: String?
        }
        let model: Model
    }

    init(contentsOf url: URL) throws {
        let model = try JSONDecoder().decode(File.self, from: Data(contentsOf: url, options: .mappedIfSafe)).model
        var scalarTokens: [UInt32: Int32] = [:]
        for (token, identifier) in model.vocab {
            let scalars = token.unicodeScalars
            if scalars.count == 1, let scalar = scalars.first { scalarTokens[scalar.value] = identifier }
        }
        self.scalarTokens = scalarTokens
        let unknownToken = model.unk_token.flatMap { model.vocab[$0] } ?? 3
        self.unknownToken = unknownToken
        byteTokens = (0..<256).map { model.vocab[String(format: "<0x%02X>", $0)] ?? unknownToken }
        merges = BytePairMerges(pairs: model.merges, vocabulary: model.vocab)
    }

    /// The tokens of `text`, without the tokens that mark a sequence's beginning and end.
    func encode(_ text: String) -> [Int32] {
        var tokens: [Int32] = []
        tokens.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            let value = scalar == " " ? 0x2581 : scalar.value
            if let token = scalarTokens[value] {
                tokens.append(token)
            } else {
                tokens.append(contentsOf: String(scalar).utf8.map { byteTokens[Int($0)] })
            }
        }
        return merges.apply(to: tokens)
    }
}
