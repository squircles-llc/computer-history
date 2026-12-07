import Foundation

/// Cuts text into passages of whole lines, so that each passage can be stored once however
/// often it appears, indexed for search, and read by the search model in one piece. Where a
/// passage ends depends only on the lines near the end, so a change in one place leaves the
/// passages elsewhere as they were.
nonisolated enum TextPassages {
    /// A passage is not ended before it has this many characters, unless the text ends.
    static let minimumLength = 400
    /// A passage does not grow past this many characters: about what the search model
    /// reads at once.
    static let maximumLength = 1200

    static func split(_ lines: [String]) -> [String] {
        var passages: [String] = []
        var current: [String] = []
        var length = 0
        func close() {
            guard !current.isEmpty else { return }
            passages.append(current.joined(separator: "\n"))
            current = []
            length = 0
        }
        for line in lines {
            if length + line.count + 1 > maximumLength { close() }
            current.append(line)
            length += line.count + 1
            if length >= minimumLength, hash(line) & 7 == 0 { close() }
        }
        close()
        return passages
    }

    /// Lines with those longer than a passage cut into several, at a space where there is
    /// one. Text that has a place for each line must not go through this.
    static func breakingLongLines(_ lines: [String]) -> [String] {
        guard lines.contains(where: { $0.count > maximumLength }) else { return lines }
        return lines.flatMap { line -> [String] in
            var pieces: [String] = []
            var rest = Substring(line)
            while rest.count > maximumLength {
                let limit = rest.index(rest.startIndex, offsetBy: maximumLength)
                let cut = rest[..<limit].lastIndex(of: " ").map { rest.index(after: $0) } ?? limit
                pieces.append(String(rest[..<cut]))
                rest = rest[cut...]
            }
            if !rest.isEmpty { pieces.append(String(rest)) }
            return pieces
        }
    }

    /// FNV-1a. `Hasher` gives different values in each run of the app; passage ends must not.
    private static func hash(_ line: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in line.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        // The low bits of FNV-1a mix poorly for short inputs.
        return hash ^ (hash >> 15)
    }
}
