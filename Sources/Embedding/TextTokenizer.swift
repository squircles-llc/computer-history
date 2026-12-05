import Foundation

/// Splits text into the token identifiers the embedding model was trained on.
///
/// The model's tokenizer is byte-pair encoding over the whole text: a space becomes "▁",
/// every character starts as a token of its own (or as its UTF-8 bytes when the
/// vocabulary lacks it), and the adjacent pair with the highest-ranked merge is joined
/// until no pair has one. The vocabulary and merges are read from the `tokenizer.json`
/// that ships with the model.
nonisolated struct TextTokenizer: Sendable {
    static let paddingToken: Int32 = 0
    static let endToken: Int32 = 1
    static let beginningToken: Int32 = 2

    private struct Merge {
        let rank: Int32
        let token: Int32
    }

    private let scalarTokens: [UInt32: Int32]
    private let byteTokens: [Int32]
    private let unknownToken: Int32
    private let merges: [UInt64: Merge]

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
        var merges: [UInt64: Merge] = [:]
        merges.reserveCapacity(model.merges.count)
        for (rank, pair) in model.merges.enumerated() where pair.count == 2 {
            guard let first = model.vocab[pair[0]], let second = model.vocab[pair[1]],
                  let joined = model.vocab[pair[0] + pair[1]] else { continue }
            merges[Self.key(first, second)] = Merge(rank: Int32(rank), token: joined)
        }
        self.merges = merges
    }

    private static func key(_ first: Int32, _ second: Int32) -> UInt64 {
        UInt64(UInt32(bitPattern: first)) << 32 | UInt64(UInt32(bitPattern: second))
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
        guard tokens.count > 1 else { return tokens }

        // Tokens form a doubly linked list by index, so joining a pair is constant time. A
        // heap holds every adjacent pair that has a merge, best rank first and leftmost
        // first among equals. An entry is checked against the list when it is taken out,
        // since joins may have changed either side meanwhile.
        var next = Array(1...tokens.count)
        var previous = Array(-1..<tokens.count - 1)
        var isAlive = [Bool](repeating: true, count: tokens.count)
        var heap = Heap()
        func candidate(at index: Int) -> Heap.Entry? {
            let following = next[index]
            guard following < tokens.count, let merge = merges[Self.key(tokens[index], tokens[following])] else { return nil }
            return Heap.Entry(rank: merge.rank, index: Int32(index), first: tokens[index], second: tokens[following], joined: merge.token)
        }
        for index in 0..<tokens.count - 1 {
            if let entry = candidate(at: index) { heap.insert(entry) }
        }
        while let entry = heap.removeFirst() {
            let index = Int(entry.index)
            let following = next[index]
            guard isAlive[index], following < tokens.count, tokens[index] == entry.first, tokens[following] == entry.second
            else { continue }
            tokens[index] = entry.joined
            isAlive[following] = false
            next[index] = next[following]
            if next[following] < tokens.count { previous[next[following]] = index }
            if let entry = candidate(at: index) { heap.insert(entry) }
            if previous[index] >= 0, let entry = candidate(at: previous[index]) { heap.insert(entry) }
        }
        return tokens.indices.filter { isAlive[$0] }.map { tokens[$0] }
    }

    /// A binary min-heap of merge candidates.
    private struct Heap {
        struct Entry {
            let rank: Int32
            let index: Int32
            let first: Int32
            let second: Int32
            let joined: Int32

            func precedes(_ other: Entry) -> Bool {
                rank != other.rank ? rank < other.rank : index < other.index
            }
        }

        private var entries: [Entry] = []

        mutating func insert(_ entry: Entry) {
            entries.append(entry)
            var child = entries.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard entries[child].precedes(entries[parent]) else { break }
                entries.swapAt(child, parent)
                child = parent
            }
        }

        mutating func removeFirst() -> Entry? {
            guard let first = entries.first else { return nil }
            let last = entries.removeLast()
            guard !entries.isEmpty else { return first }
            entries[0] = last
            var parent = 0
            while true {
                var smallest = parent
                for child in [2 * parent + 1, 2 * parent + 2] where child < entries.count && entries[child].precedes(entries[smallest]) {
                    smallest = child
                }
                guard smallest != parent else { break }
                entries.swapAt(parent, smallest)
                parent = smallest
            }
            return first
        }
    }
}
