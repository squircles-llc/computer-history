import Foundation

/// The text one source gave at one moment: passages in order, each in a part. Every text
/// the app keeps has this shape, whatever read it. A reading and each of its passages are
/// stored once; the frames and spans that showed them name the reading.
nonisolated struct TextReading: Sendable, Equatable {
    /// What read the text.
    enum Source: String, Sendable {
        /// Text recognized in a recorded frame.
        case recognition
        /// Text read from a window's accessibility tree.
        case accessibility
    }

    /// Where a passage stood. Search weighs the parts differently.
    enum Part: Int64, Sendable {
        /// The title of the window in front.
        case title = 0
        /// Text of the window in front.
        case frontWindow = 1
        /// Text behind or beside the window in front.
        case elsewhere = 2

        /// How much a word found in this part counts in search.
        var weight: Double {
            switch self {
            case .title: 3
            case .frontWindow: 1
            case .elsewhere: 0.3
            }
        }
    }

    struct Passage: Sendable, Equatable {
        let part: Part
        let text: String
    }

    let source: Source
    let passages: [Passage]
    /// For recognized text, the box of each line outside the title, in the order of the
    /// lines: four little-endian `UInt16` per line (x, y, width, height over 65535).
    var layout: Data? = nil

    /// Text of a window's accessibility tree, one element per line.
    init(windowLines lines: [String], redactingWith redact: (String) -> String = { $0 }) {
        source = .accessibility
        passages = TextPassages.split(TextPassages.breakingLongLines(lines)).map { Passage(part: .frontWindow, text: redact($0)) }
    }

    init(source: Source, passages: [Passage], layout: Data? = nil) {
        self.source = source
        self.passages = passages
        self.layout = layout
    }

    /// The text of one part, one line per row.
    func text(of part: Part) -> String {
        passages.filter { $0.part == part }.map(\.text).joined(separator: "\n")
    }
}

nonisolated extension FrameContent {
    /// The recognized text as a reading, with the title of the window that was in front.
    func reading(title: String?) -> TextReading {
        func passages(_ part: TextReading.Part, isInFrontWindow: Bool) -> [TextReading.Passage] {
            TextPassages.split(lines.filter { $0.isInFrontWindow == isInFrontWindow }.map(\.text))
                .map { TextReading.Passage(part: part, text: $0) }
        }
        let title = (title ?? "").replacingOccurrences(of: "\n", with: " ")
        return TextReading(
            source: .recognition,
            passages: (title.isEmpty ? [] : [TextReading.Passage(part: .title, text: title)])
                + passages(.frontWindow, isInFrontWindow: true) + passages(.elsewhere, isInFrontWindow: false),
            layout: packedBoxes
        )
    }

    /// The lines and boxes of a reading of recognized text.
    init?(_ reading: TextReading) {
        guard reading.source == .recognition, let layout = reading.layout else { return nil }
        self.init(frontText: reading.text(of: .frontWindow), otherText: reading.text(of: .elsewhere), packedBoxes: layout)
    }
}
