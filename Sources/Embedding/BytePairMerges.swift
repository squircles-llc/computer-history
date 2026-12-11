import Foundation

/// The merges of a byte-pair encoding: which two adjacent tokens join into which token, and
/// in what order. The tokenizers of the app's text models share them.
nonisolated struct BytePairMerges: Sendable {
    private struct Merge {
        let rank: Int32
        let token: Int32
    }

    private let merges: [UInt64: Merge]

    /// - Parameters:
    ///   - pairs: The merges as a tokenizer's file lists them, best first: the two tokens
    ///     that join, as written in the vocabulary. A pair the vocabulary cannot join is
    ///     passed over; it keeps its rank, so the ranks are the places in the list.
    ///   - vocabulary: The token of each string.
    init(pairs: [[String]], vocabulary: [String: Int32]) {
        var merges: [UInt64: Merge] = [:]
        merges.reserveCapacity(pairs.count)
        for (rank, pair) in pairs.enumerated() where pair.count == 2 {
            guard let first = vocabulary[pair[0]], let second = vocabulary[pair[1]], let joined = vocabulary[pair[0] + pair[1]],
                  merges[Self.key(first, second)] == nil else { continue }
            merges[Self.key(first, second)] = Merge(rank: Int32(rank), token: joined)
        }
        self.merges = merges
    }

    private static func key(_ first: Int32, _ second: Int32) -> UInt64 {
        UInt64(UInt32(bitPattern: first)) << 32 | UInt64(UInt32(bitPattern: second))
    }

    /// Joins adjacent tokens until no two have a merge: each time the pair with the
    /// best-ranked merge, the leftmost among equals.
    func apply(to tokens: [Int32]) -> [Int32] {
        guard tokens.count > 1 else { return tokens }
        var tokens = tokens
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
