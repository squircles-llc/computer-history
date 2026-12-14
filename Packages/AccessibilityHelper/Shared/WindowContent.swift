import Foundation

/// What the focused window of an app shows, read from its accessibility tree as lines of text.
nonisolated struct WindowContent: Codable, Sendable, Equatable {
    var lines: [String]
    var elementCount: Int
    /// Whether the read ended before the whole tree was seen: at a limit, or because
    /// the app stopped answering.
    var isTruncated: Bool
    /// Whether the last line is the start of a longer one, cut where the text reached its
    /// limit. Its end can be the start of a secret that is no longer whole.
    var isLastLineCut = false

    /// How long the read of a window may take.
    static let maximumDuration: TimeInterval = 2
    /// The lines are together no more characters,
    static let maximumCharacterCount = 1_000_000
    /// and no more UTF-16 code units, with `unitsPerLine` counted for each line beside its
    /// own. That keeps the answer within a message (`AccessibilityChannel.maximumLength`,
    /// at two bytes a unit), whatever the characters are.
    static let maximumUnitCount = 6_000_000
    static let unitsPerLine = 8
}
