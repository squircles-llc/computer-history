import Foundation

/// Cuts a long text into blocks of lines, so that each block can be stored once however
/// often it appears. Where a block ends depends only on the lines near the end, so a
/// change in one place leaves the blocks elsewhere as they were.
nonisolated enum TextBlocks {
    static let minimumLineCount = 8
    static let maximumLineCount = 64

    static func split(_ lines: [String]) -> [String] {
        var blocks: [String] = []
        var current: [String] = []
        for line in lines {
            current.append(line)
            let endsHere = current.count >= maximumLineCount || (current.count >= minimumLineCount && hash(line) & 15 == 0)
            if endsHere {
                blocks.append(current.joined(separator: "\n"))
                current = []
            }
        }
        if !current.isEmpty { blocks.append(current.joined(separator: "\n")) }
        return blocks
    }

    /// FNV-1a. `Hasher` gives different values in each run of the app; block ends must not.
    private static func hash(_ line: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in line.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        // The low bits of FNV-1a mix poorly for short inputs.
        return hash ^ (hash >> 15)
    }
}
