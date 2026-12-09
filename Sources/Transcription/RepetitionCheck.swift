import Foundation

/// Tells text that repeats itself in a loop, the way a decoder fails, from text that does
/// not. The test is the one Whisper uses (Radford and others, 2022): text whose bytes
/// compress with zlib to less than 1 / 2.4 of their size is taken as a loop.
nonisolated enum RepetitionCheck {
    static let compressionRatioLimit = 2.4

    static func compressionRatio(of text: String) -> Double {
        let data = Data(text.utf8)
        guard !data.isEmpty, let compressed = try? (data as NSData).compressed(using: .zlib) as Data, !compressed.isEmpty else { return 0 }
        return Double(data.count) / Double(compressed.count)
    }

    static func isLooping(_ text: String) -> Bool {
        compressionRatio(of: text) > compressionRatioLimit
    }
}
