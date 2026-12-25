import Foundation

/// The words of the front window of readings that searches looked at lately, each as the
/// sorted numbers `WordIndex.words` gives, by the reading's hash. A reading's hash names its
/// passages and their parts, so the words under a hash never change, and an identifier given
/// again to another reading has another hash: what is held is never wrong. It is emptied
/// whenever readings are deleted all the same, because the numbers of common words can be
/// guessed, and deleted text is not kept in memory. Searches typed a letter at a time come
/// back to the same visits, whose readings are then not split into words again.
///
/// It holds at most `budget` bytes of numbers and keys, and forgets the readings used least
/// recently.
nonisolated struct ReadingWords {
    /// 4 MiB: the words of about 3,000 readings of a page of text, about as many as the
    /// searches of a few letters typed look at.
    static let budget = 4 << 20
    /// What an entry costs besides its words: the hash, the array and the dictionary's slot.
    private static let entryCost = 64

    private var entries: [Data: (words: [UInt64], used: UInt64)] = [:]
    private var bytes = 0
    private var clock: UInt64 = 0

    /// The words of the reading with this hash, when they are held.
    mutating func words(ofReading hash: Data) -> [UInt64]? {
        guard let entry = entries[hash] else { return nil }
        clock += 1
        entries[hash]?.used = clock
        return entry.words
    }

    /// Holds the words of the reading with this hash, and forgets the readings used least
    /// recently while more than `budget` bytes are held, down to three quarters of it, so
    /// that forgetting happens seldom.
    mutating func hold(_ words: [UInt64], ofReading hash: Data) {
        clock += 1
        if let old = entries.updateValue((words, clock), forKey: hash) { bytes -= Self.cost(of: old.words) }
        bytes += Self.cost(of: words)
        guard bytes > Self.budget else { return }
        for (hash, entry) in entries.sorted(by: { $0.value.used < $1.value.used }) {
            guard bytes > Self.budget * 3 / 4 else { break }
            entries[hash] = nil
            bytes -= Self.cost(of: entry.words)
        }
    }

    /// Whether no reading's words are held.
    var isEmpty: Bool { entries.isEmpty }

    private static func cost(of words: [UInt64]) -> Int { words.count * MemoryLayout<UInt64>.size + entryCost }
}
