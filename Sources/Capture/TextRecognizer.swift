import CoreText
import CoreVideo
import Foundation
import Vision

/// Reads the text of frames for `TextIndexer`.
nonisolated protocol TextReader: Sendable {
    /// What the text it reads is made by: the reader and the version of how it is set. The
    /// library reads every frame again when it changes (`Library.prepareText(for:)`).
    var provenance: String { get }
    /// Gets ready to read, before the first frame.
    func prepare() async throws
    /// Reads a frame, captured just now or decoded from its chunk.
    func recognize(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> FrameContent
}

/// Finds the text in a captured frame, with Vision, in every script Vision has a model for.
///
/// - Vision detects the script of each line and reads it with the model for it
///   (`automaticallyDetectsLanguage`). Without that it reads every line with the model of
///   the first language in its list, English when none is given, and text in another
///   script comes back as Latin letters.
/// - It is given the languages the user prefers that it has a model for, ordered by
///   `RecognitionLanguages`. With a language written in Chinese characters or kana first,
///   more of the lines of Latin letters that hold a phrase in that script are read with it.
/// - It looks for text of any height (`minimumTextHeightFraction` of 0): Vision then reads
///   the picture at its full resolution. With the default, 1/32 of the picture's height,
///   it scales a frame down, and small text is misread or missed.
/// - A frame wider or taller than Vision reads well whole is read in tiles, all at once
///   (`RecognitionTiles`).
/// - No language correction: it pulls what was read towards words of a dictionary, and a
///   screen is full of names, paths, code and numbers that are in none.
nonisolated struct TextRecognizer: TextReader {
    /// The languages the user prefers, most preferred first, as the system names them
    /// (`Locale.preferredLanguages`). Asked for each frame, so that a change in System
    /// Settings applies from the next frame on.
    let preferredLanguages: @Sendable () -> [String]

    /// The version of how frames are read here, in `provenance`. A change to how the request
    /// is set, to the tiles or to how their lines are joined raises it.
    static let processingVersion = 1

    /// The languages Vision has a model for at the accurate level.
    static let supportedLanguages = RecognizeTextRequest().supportedRecognitionLanguages

    /// The revision of Vision's reader and the version of how it is set. The languages are
    /// not in it: a frame is read with the languages the user had when it was captured.
    var provenance: String {
        "vision-recognizetext-\(RecognizeTextRequest().revision)-processing\(Self.processingVersion)"
    }

    /// The text a line of the sample image says.
    static let sampleText = "Ready to read"

    struct NotReady: LocalizedError {
        var errorDescription: String? { "Vision did not read the sample line" }
    }

    /// Has Vision get its models ready, by reading a sample line of text. Vision loads a
    /// model when a recognition first needs it: the one that finds lines for any image, the
    /// one that reads them only once a line is found, so an image without text leaves the
    /// second unloaded. The first time a build of the app uses a model, Vision also has it
    /// compiled for the Neural Engine, which takes from a few seconds to a minute while
    /// other work keeps the Neural Engine busy. Throws `NotReady` when the line was not read.
    func prepare() async throws {
        let lines = Self.content(of: try await request.perform(on: Self.sampleImage)).lines
        guard lines.contains(where: { $0.text == Self.sampleText }) else { throw NotReady() }
    }

    private static let sampleImage: CGImage = {
        let width = 512, height = 96
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, 40, nil)!
        let text = NSAttributedString(string: sampleText, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        context.setFillColor(gray: 0, alpha: 1)
        context.textPosition = CGPoint(x: 24, y: 32)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return context.makeImage()!
    }()

    func recognize(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> FrameContent {
        try await Self.content(of: pixelBuffer, with: request)
    }

    /// The request a frame is read with now.
    var request: RecognizeTextRequest {
        Self.request(languages: RecognitionLanguages.ordered(preferred: preferredLanguages(), supported: Self.supportedLanguages))
    }

    /// A request to read every script, with `languages` as the languages to expect.
    static func request(languages: [Locale.Language]) -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeightFraction = 0
        // Vision's own default, English, stands when it has a model for none of the user's languages.
        if !languages.isEmpty { request.recognitionLanguages = languages }
        return request
    }

    /// The lines of a picture, read with `request`, in tiles where it is larger than Vision
    /// reads well whole. The tiles are read at once, at the priority of the task that asks:
    /// a request costs about as much processor time either way, and the frame is read in
    /// about a quarter of the time, so the queue of frames keeps up with a busy hour.
    static func content(of pixelBuffer: CVReadOnlyPixelBuffer, with request: RecognizeTextRequest) async throws -> FrameContent {
        // Vision only reads the buffer, which nothing mutates once it has been captured.
        let buffer = pixelBuffer.withUnsafeBuffer { UnsafeBuffer(value: $0) }
        let tiles = RecognitionTiles(pixelWidth: CVPixelBufferGetWidth(buffer.value), pixelHeight: CVPixelBufferGetHeight(buffer.value))
        guard tiles.tiles.count > 1 else {
            return FrameContent(lines: tiles.lines(from: [try await request.perform(on: buffer.value).compactMap { reading(of: $0, in: tiles.tiles[0].rect) }]))
        }
        let readings = try await withThrowingTaskGroup(of: (Int, [RecognitionTiles.Reading]).self) { group in
            for (index, tile) in tiles.tiles.enumerated() {
                var request = request
                // Vision's origin is the bottom-left corner.
                request.regionOfInterest = NormalizedRect(
                    x: tile.rect.minX, y: 1 - tile.rect.maxY, width: tile.rect.width, height: tile.rect.height
                )
                group.addTask { (index, try await request.perform(on: buffer.value).compactMap { reading(of: $0, in: tile.rect) }) }
            }
            var readings = [[RecognitionTiles.Reading]](repeating: [], count: tiles.tiles.count)
            for try await (index, read) in group { readings[index] = read }
            return readings
        }
        return FrameContent(lines: tiles.lines(from: readings))
    }

    private static func content(of observations: [RecognizedTextObservation]) -> FrameContent {
        FrameContent(lines: observations.compactMap { reading(of: $0, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }.map {
            FrameContent.Line(text: $0.text, box: $0.box)
        })
    }

    /// A line Vision found in the part `rect` of the frame.
    private static func reading(of observation: RecognizedTextObservation, in rect: CGRect) -> RecognitionTiles.Reading? {
        guard let candidate = observation.topCandidates(1).first else { return nil }
        let text = candidate.string.replacingOccurrences(of: "\n", with: " ")
        let box = frameRect(observation.boundingBox.cgRect, in: rect)
        return RecognitionTiles.Reading(text: text, box: box) { pieces(of: candidate, in: rect) ?? [RecognitionTiles.Piece(text: text, box: box, followsSpace: false)] }
    }

    /// A rectangle Vision gives, in units of the part it read with its origin at the
    /// bottom-left corner, as a unit rectangle of the frame with a top-left origin, as the
    /// library stores it.
    private static func frameRect(_ box: CGRect, in rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + box.minX * rect.width, y: rect.minY + (1 - box.maxY) * rect.height, width: box.width * rect.width, height: box.height * rect.height)
    }

    /// A line in its characters, for where it crosses from one tile's zone into the next.
    /// Vision gives the box of a whole word for any part of it, so each word's box is shared
    /// out evenly among its characters: where a character stands decides only which zone
    /// keeps it, and the zones end 200 pixels from the tiles' edges. A word Vision gives no
    /// box for goes with the word before it, or with the first one; `nil` when Vision gives a
    /// box for none.
    private static func pieces(of candidate: RecognizedText, in rect: CGRect) -> [RecognitionTiles.Piece]? {
        let string = candidate.string
        var pieces: [RecognitionTiles.Piece] = []
        var pending = "", followsSpace = false
        var index = string.startIndex
        while index < string.endIndex {
            guard !string[index].isWhitespace else {
                if pending.isEmpty { followsSpace = true } else { pending += " " }
                index = string.index(after: index)
                continue
            }
            let end = string[index...].firstIndex(where: \.isWhitespace) ?? string.endIndex
            let word = string[index..<end]
            defer { index = end }
            guard let wordBox = candidate.boundingBox(for: index..<end)?.boundingBox.cgRect, !wordBox.isEmpty else {
                if let last = pieces.popLast() {
                    pieces.append(RecognitionTiles.Piece(text: last.text + (followsSpace ? " " : "") + word, box: last.box, followsSpace: last.followsSpace))
                    followsSpace = false
                } else {
                    pending += word
                }
                continue
            }
            let box = frameRect(wordBox, in: rect), width = box.width / Double(word.count)
            for (offset, character) in word.enumerated() {
                let text = offset == 0 ? pending + String(character) : String(character)
                let characterBox = CGRect(x: box.minX + Double(offset) * width, y: box.minY, width: width, height: box.height)
                pieces.append(RecognitionTiles.Piece(text: text, box: characterBox, followsSpace: offset == 0 && followsSpace))
            }
            pending = ""
            followsSpace = false
        }
        return pieces.isEmpty ? nil : pieces
    }
}

/// Carries a pixel buffer that is only ever read across a concurrency boundary.
private nonisolated struct UnsafeBuffer: @unchecked Sendable {
    let value: CVPixelBuffer
}
