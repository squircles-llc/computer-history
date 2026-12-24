import Foundation

/// A set of identifiers of the library's rows, as one bit for each identifier up to the
/// highest it holds: identifier `i` is bit `i % 64` of word `i / 64`. Asking whether it holds
/// an identifier costs the same however many it holds, which is what a search asks of the
/// rows it may give, once for each row it looks at.
nonisolated struct IdentifierSet: Sendable {
    /// The bits, in the layout the word index reads.
    private(set) var words: [UInt64] = []

    init() {}

    init(words: [UInt64]) { self.words = words }

    init(_ identifiers: some Sequence<Int64>) {
        for identifier in identifiers { insert(identifier) }
    }

    mutating func remove(_ identifier: Int64) {
        guard identifier >= 0 else { return }
        let word = Int(identifier / 64)
        if word < words.count { words[word] &= ~(1 << UInt64(identifier % 64)) }
    }

    mutating func insert(_ identifier: Int64) {
        guard identifier >= 0 else { return }
        let word = Int(identifier / 64)
        if word >= words.count { words.append(contentsOf: repeatElement(0, count: max(word + 1, words.count * 2) - words.count)) }
        words[word] |= 1 << UInt64(identifier % 64)
    }

    func contains(_ identifier: Int64) -> Bool {
        guard identifier >= 0 else { return false }
        let word = Int(identifier / 64)
        return word < words.count && words[word] & (1 << UInt64(identifier % 64)) != 0
    }

    var isEmpty: Bool {
        words.allSatisfy { $0 == 0 }
    }

    /// How many identifiers it holds.
    var count: Int {
        words.reduce(0) { $0 + $1.nonzeroBitCount }
    }

    /// The identifiers it holds, in order.
    var identifiers: [Int64] {
        var identifiers: [Int64] = []
        for (index, word) in words.enumerated() where word != 0 {
            var rest = word
            while rest != 0 {
                identifiers.append(Int64(index * 64 + rest.trailingZeroBitCount))
                rest &= rest - 1
            }
        }
        return identifiers
    }
}
