import CryptoKit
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
        /// What the system says a window is: its title, the address of its page, its document.
        case window
        /// Speech heard in a recorded sound, as the transcription model wrote it.
        case transcription
        /// What an app said it played: its title, artist and album.
        case nowPlaying
    }

    /// Where a passage stood, or what it is of a window.
    enum Part: Int64, Sendable {
        /// The title of a window.
        case title = 0
        /// Text of the window in front.
        case frontWindow = 1
        /// Text behind or beside the window in front.
        case elsewhere = 2
        /// The address of the page a window shows.
        case address = 3
        /// The file a window shows, as its app names it.
        case document = 4
        /// What was said.
        case speech = 5
        /// What played: its title, artist and album, one to a line.
        case playing = 6
    }

    struct Passage: Sendable, Equatable {
        let part: Part
        let text: String

        /// What names the text in the library, which keeps each text once: the first 16
        /// bytes of the SHA-256 of its UTF-8.
        var hash: Data { Data(SHA256.hash(data: Data(text.utf8)).prefix(16)) }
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

    /// What was said in one stretch of speech.
    init(speech text: String) {
        source = .transcription
        passages = TextPassages.split(TextPassages.breakingLongLines([text])).map { Passage(part: .speech, text: $0) }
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
    /// The recognized text as a reading.
    var reading: TextReading {
        func passages(_ part: TextReading.Part, isInFrontWindow: Bool) -> [TextReading.Passage] {
            TextPassages.split(lines.filter { $0.isInFrontWindow == isInFrontWindow }.map(\.text))
                .map { TextReading.Passage(part: part, text: $0) }
        }
        return TextReading(
            source: .recognition,
            passages: passages(.frontWindow, isInFrontWindow: true) + passages(.elsewhere, isInFrontWindow: false),
            layout: packedBoxes
        )
    }

    /// The lines and boxes of a reading of recognized text.
    init?(_ reading: TextReading) {
        guard reading.source == .recognition, let layout = reading.layout else { return nil }
        self.init(frontText: reading.text(of: .frontWindow), otherText: reading.text(of: .elsewhere), packedBoxes: layout)
    }
}

nonisolated extension WindowValue {
    /// What the system says the window is, as a reading, so that search finds the window
    /// by its title, by the address of its page and by its document. `nil` for a window
    /// that has none of them.
    var descriptionReading: TextReading? {
        func passage(_ part: TextReading.Part, _ text: String?) -> TextReading.Passage? {
            let text = (text ?? "").replacingOccurrences(of: "\n", with: " ").prefix(TextPassages.maximumLength)
            return text.isEmpty ? nil : TextReading.Passage(part: part, text: String(text))
        }
        // A browser names the page's address as its document as well; it is kept once.
        let passages = [passage(.title, title), passage(.address, url), passage(.document, document == url ? nil : document)]
            .compactMap(\.self)
        return passages.isEmpty ? nil : TextReading(source: .window, passages: passages)
    }
}
