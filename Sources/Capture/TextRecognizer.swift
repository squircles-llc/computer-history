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
    /// - Parameters:
    ///   - earlier: What this reader gave for the frame of the same display that was read just
    ///     before this one, in the order they were captured: what did not change since is
    ///     taken from it instead of being read again.
    ///   - noise: How far a pixel value may be from the same pixel of the earlier frame where
    ///     the screen did not change: 0 for frames just captured, the encoder's error for
    ///     frames decoded from their chunk (`ChunkFrames.decodingNoise`).
    func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8) async throws -> FrameText
}

/// The text a reader read in a frame, and what it keeps of the frame to read the next one of
/// the same display.
nonisolated struct FrameText: Sendable {
    /// The lines of the whole frame, whatever part of it was read again.
    let content: FrameContent
    /// The reader's own record of the frame, given back to it with the next frame.
    let record: (any Sendable)?
}

/// Finds the text in a captured frame, with Vision, in every script Vision has a model for.
///
/// - Vision detects the script of each line and reads it with the model for it
///   (`automaticallyDetectsLanguage`). Without that it reads every line with the model of
///   the first language in its list, English when none is given, and text in another
///   script comes back as Latin letters.
/// - It reads the same way for every user, whatever languages the user has set: each tile
///   once with Chinese first and, where that can have misread, again with English first
///   (`Passes`).
/// - It looks for text of any height (`minimumTextHeight` of 0): Vision then reads
///   the picture at its full resolution. With the default, 1/32 of the picture's height,
///   it scales a frame down, and small text is misread or missed.
/// - A frame wider or taller than Vision reads well whole is read in tiles
///   (`RecognitionTiles`), one after another or at once by the priority it is read at
///   (`Order`), and of a frame read after another of the same display only the tiles that
///   changed are read again; a tile of one color is not read
///   (`read(_:with:after:noise:order:)`).
/// - No language correction: it pulls what was read towards words of a dictionary, and a
///   screen is full of names, paths, code and numbers that are in none.
nonisolated struct TextRecognizer: TextReader {
    /// The languages of the first reading of a tile, the same for every user: Chinese first,
    /// so that a Latin line that holds a phrase in Chinese characters or kana is read with
    /// the model that reads both.
    static let firstLanguages = [Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US")]
    /// The languages of the second reading, of a tile whose first reading found no line or a
    /// letter outside the Latin script: English first, with which Vision reads every other
    /// script with that script's own model.
    static let secondLanguages = [Locale.Language(identifier: "en-US")]

    /// The version of how frames are read here, in `provenance`. A change to how the request
    /// is set, to the tiles or to how their lines are joined raises it.
    static let processingVersion = 2

    /// The revision of Vision's reader and the version of how it is set.
    var provenance: String {
        "vision-recognizetext-revision\(VNRecognizeTextRequest.currentRevision)-processing\(Self.processingVersion)"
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
        let sample = Self.sample
        let lines = try await Self.perform(Self.firstLanguages, in: CGRect(x: 0, y: 0, width: 1, height: 1), whole: true, with: VNImageRequestHandler(cvPixelBuffer: sample.value))
        guard lines.contains(where: { $0.text == Self.sampleText }) else { throw NotReady() }
    }

    /// A pixel buffer, as every frame is: Vision converts an image it is given as a `CGImage`
    /// through Core Image (`Documentation/Lessons.md`).
    private static let sample: UnsafeBuffer = {
        let width = 512, height = 96
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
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
        return UnsafeBuffer(value: buffer)
    }()

    func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8) async throws -> FrameText {
        try await Self.read(pixelBuffer, with: Self.passes, after: earlier?.record as? Record, noise: noise)
    }

    /// How a tile is read.
    static let passes = Passes(first: firstLanguages, second: secondLanguages)

    /// The readings of a tile: a first with one request, and a second with another where the
    /// first could have misread.
    ///
    /// Vision reads a whole line with the model of one language, and its first language
    /// decides which for a line it is not sure of. Measured on drawn pages of every script:
    /// with Chinese first, a Chinese phrase inside a Latin line is read whole, but some lines
    /// of Korean are read as Chinese characters or not found at all, and Russian and Hindi
    /// are read a little worse; with English first, all of these are read, but the Chinese
    /// phrase comes back as Latin letters. So, as a reader with models for several languages
    /// reads a word with each and keeps one (Tesseract's recognition with several languages),
    /// a tile is read with both where they can differ, and of each line the reading of the
    /// model that reads its script is kept (`chosen(first:second:)`). A tile whose first
    /// reading found lines of Latin letters only is read once: there the two read alike. One
    /// whose first reading found nothing is read again, since a lone line of Korean can be
    /// missed with Chinese first; a tile of one color, where there is nothing to miss, is
    /// not read at all (`read(_:with:after:noise:order:)`).
    struct Passes: Sendable {
        /// The languages to expect in each reading.
        let first: [Locale.Language]
        let second: [Locale.Language]?
    }

    /// A request to read every script, with `languages` as the languages to expect.
    static func request(languages: [Locale.Language]) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeight = 0
        request.recognitionLanguages = languages.compactMap { language in supportedLanguages.first { Locale.Language(identifier: $0) == language } }
        return request
    }

    /// The identifiers of the languages Vision reads at the accurate level.
    private static let supportedLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        return (try? request.supportedRecognitionLanguages()) ?? []
    }()

    /// How the tiles of a frame still to be read are read.
    ///
    /// Vision has two APIs that run the same revision of the reader and, on tiles that start
    /// and end on whole pixels, read the same lines. Its request-handler API
    /// (`VNRecognizeTextRequest`) took about 30% less processor time and energy a tile
    /// (measured on frames of 5,120 × 2,880), but Vision does its requests one at a time,
    /// from however many threads they come. Its Swift API (`RecognizeTextRequest`) reads the
    /// tiles at once, and a frame in about a third of the time. So a frame read in the
    /// background, where only the cost counts, is read with the first, one tile after
    /// another; a frame someone waits for is read with the second, all its tiles at once.
    enum Order: Sendable {
        /// The request-handler API, one tile after another.
        case oneAfterAnother
        /// The Swift API, the tiles at once.
        case atOnce

        /// The order for the priority a task runs at: at once from user-initiated priority up.
        init(_ priority: TaskPriority) {
            self = priority >= .userInitiated ? .atOnce : .oneAfterAnother
        }
    }

    /// The lines Vision reads in the part `part` of an image with its request-handler API, with
    /// `languages` to expect.
    ///
    /// The call waits inside itself until the reading is done, so it is made on the reader's
    /// own thread (`thread`), never on the threads tasks share. A raise of the task while it
    /// waits raises that thread. A request is not cancelled once it has begun
    /// (`VNRequest.cancel()` was measured to take 16 s to return); a cancelled task begins no
    /// further request, and the one in work ends within a fraction of a second at the raised
    /// priority.
    private static func perform(
        _ languages: [Locale.Language], in part: CGRect, whole: Bool, with handler: VNImageRequestHandler
    ) async throws -> [RecognitionTiles.Reading] {
        try Task.checkCancellation()
        let request = Self.request(languages: languages)
        // Vision's origin is the bottom-left corner.
        if !whole { request.regionOfInterest = CGRect(x: part.minX, y: 1 - part.maxY, width: part.width, height: part.height) }
        try await withTaskExecutorPreference(thread) {
            try await withTaskPriorityEscalationHandler {
                try handler.perform([request])
            } onPriorityEscalated: { _, priority in
                thread.raise(to: priority)
            }
        }
        return (request.results ?? []).compactMap { reading(of: $0, in: part) }
    }

    /// The lines Vision reads in the part `part` of a picture with its Swift API, with
    /// `languages` to expect: the same request as `request(languages:)`.
    ///
    /// As with the request-handler API, a request is not cancelled once it has begun: it runs
    /// in a task of its own, which does not take the cancellation of the task that waits for
    /// it, since Vision logs a request cancelled through its task as an error. Waiting for that
    /// task raises it to the priority of the task that waits.
    private static func perform(_ languages: [Locale.Language], in part: CGRect, whole: Bool, of buffer: UnsafeBuffer) async throws -> [RecognitionTiles.Reading] {
        try Task.checkCancellation()
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeightFraction = 0
        request.recognitionLanguages = languages
        // Vision's origin is the bottom-left corner.
        if !whole { request.regionOfInterest = NormalizedRect(x: part.minX, y: 1 - part.maxY, width: part.width, height: part.height) }
        let observations = try await Task { try await request.perform(on: buffer.value) }.value
        return observations.compactMap { reading(of: $0, in: part) }
    }

    /// The thread the request-handler API's requests wait on (`perform`). One is enough:
    /// Vision does that API's requests one at a time (six tiles asked for at once on six
    /// threads took as long as one after another).
    private static let thread = QueueTaskExecutor(label: "Capture.TextRecognizer")

    /// What is kept of a frame to read the next one: its pixels and what each tile read.
    struct Record: @unchecked Sendable {
        /// Only ever read, as the frame it was captured as.
        let pixels: CVPixelBuffer
        let tiles: RecognitionTiles
        let readings: [[RecognitionTiles.Reading]]
    }

    /// The lines of a picture, read with `passes`, in tiles where it is larger than Vision
    /// reads well whole (`RecognitionTiles`). A tile whose pixels are those of the same tile of
    /// `earlier`, within `noise`, keeps what was read in it there: Vision reads a tile from its
    /// own pixels alone, so it would read the same. Of the others, a tile whose pixels are all
    /// of one color (`PixelUniformity`) is not read: Vision finds no line in it, with either
    /// request. The rest are read in `order`, or, when it is `nil`, in the order for the
    /// priority of the task that asks, which is looked at again before each tile: a frame
    /// raised while it is read has the tiles still to be read read at once.
    static func read(
        _ pixelBuffer: CVReadOnlyPixelBuffer, with passes: Passes, after earlier: Record?, noise: UInt8, order: Order? = nil
    ) async throws -> FrameText {
        // Vision only reads the buffer, which nothing mutates once it has been captured.
        let buffer = pixelBuffer.withUnsafeBuffer { UnsafeBuffer(value: $0) }
        let tiles = RecognitionTiles(pixelWidth: CVPixelBufferGetWidth(buffer.value), pixelHeight: CVPixelBufferGetHeight(buffer.value))
        let whole = tiles.tiles.count == 1
        var readings = [[RecognitionTiles.Reading]?](repeating: nil, count: tiles.tiles.count)
        if let earlier, earlier.tiles == tiles {
            let changed = PixelChanges.changed(tiles.tiles.map(\.rect), from: earlier.pixels, to: buffer.value, tolerance: noise)
            for index in readings.indices where !changed[index] { readings[index] = earlier.readings[index] }
        }
        // A tile of one color holds no line, whatever it held in the earlier frame.
        let unread = readings.indices.filter { readings[$0] == nil }
        for (index, isUniform) in zip(unread, PixelUniformity.isUniform(unread.map { tiles.tiles[$0].rect }, of: buffer.value)) where isUniform {
            readings[index] = []
        }
        while let next = readings.firstIndex(where: { $0 == nil }) {
            switch order ?? Order(Task.currentPriority) {
            case .oneAfterAnother:
                readings[next] = try await read(tiles.tiles[next].rect, with: passes) { languages, rect in
                    try await perform(languages, in: rect, whole: whole, with: VNImageRequestHandler(cvPixelBuffer: buffer.value))
                }
            case .atOnce:
                let pending = readings.indices.filter { readings[$0] == nil }
                try await withThrowingTaskGroup(of: (Int, [RecognitionTiles.Reading]).self) { group in
                    for index in pending {
                        group.addTask {
                            (index, try await read(tiles.tiles[index].rect, with: passes) { try await perform($0, in: $1, whole: whole, of: buffer) })
                        }
                    }
                    for try await (index, tileReadings) in group { readings[index] = tileReadings }
                }
            }
        }
        let all = readings.map { $0 ?? [] }
        return FrameText(content: FrameContent(lines: tiles.lines(from: all)), record: Record(pixels: buffer.value, tiles: tiles, readings: all))
    }

    /// The lines of one tile, read once or twice (`Passes`) with `perform`.
    private static func read(
        _ rect: CGRect, with passes: Passes, perform: @Sendable ([Locale.Language], CGRect) async throws -> [RecognitionTiles.Reading]
    ) async throws -> [RecognitionTiles.Reading] {
        let first = try await perform(passes.first, rect)
        guard let second = passes.second, first.isEmpty || first.contains(where: { $0.text.unicodeScalars.contains(where: Script.isLetterOutsideLatin) }) else {
            return first
        }
        return chosen(first: first, second: try await perform(second, rect))
    }

    /// Of two readings of a tile, each line once. Of a line both read, the first's where it
    /// holds Chinese characters or kana and the second's holds no hangul: the second reads a
    /// Chinese phrase in a Latin line as Latin or Cyrillic letters, and the first reads Korean
    /// as Chinese characters. Otherwise the second's, which reads the other scripts better. A
    /// line only one of them read is kept from that one. Two readings are of one line when
    /// they share more than half of the smaller box: a line misread can be found shorter.
    static func chosen(first: [RecognitionTiles.Reading], second: [RecognitionTiles.Reading]) -> [RecognitionTiles.Reading] {
        func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
        func isSameLine(_ a: CGRect, _ b: CGRect) -> Bool { area(a.intersection(b)) > min(area(a), area(b)) / 2 }
        func hasHanOrKana(_ reading: RecognitionTiles.Reading) -> Bool { reading.text.unicodeScalars.contains(where: Script.isHanOrKana) }
        var kept: [RecognitionTiles.Reading] = []
        var taken = Set<Int>()
        for line in second {
            let same = first.indices.filter { !taken.contains($0) && isSameLine(first[$0].box, line.box) }
            taken.formUnion(same)
            if let chinese = same.first(where: { hasHanOrKana(first[$0]) }), !line.text.unicodeScalars.contains(where: Script.isHangul) {
                kept.append(first[chinese])
            } else {
                kept.append(line)
            }
        }
        kept += first.indices.filter { !taken.contains($0) }.map { first[$0] }
        return kept
    }

    /// A line Vision's request-handler API found in the part `rect` of the frame.
    private static func reading(of observation: VNRecognizedTextObservation, in rect: CGRect) -> RecognitionTiles.Reading? {
        guard let candidate = observation.topCandidates(1).first else { return nil }
        // Vision does not change a reading once it has given it.
        let recognized = Recognized(value: candidate)
        return reading(candidate.string, box: observation.boundingBox, in: rect) { (try? recognized.value.boundingBox(for: $0))?.boundingBox }
    }

    /// A line Vision's Swift API found in the part `rect` of the frame.
    private static func reading(of observation: RecognizedTextObservation, in rect: CGRect) -> RecognitionTiles.Reading? {
        guard let candidate = observation.topCandidates(1).first else { return nil }
        return reading(candidate.string, box: observation.boundingBox.cgRect, in: rect) { candidate.boundingBox(for: $0)?.boundingBox.cgRect }
    }

    /// A line of text `string` in the box `box`, both as Vision gives them in the part `rect`,
    /// with `wordBox` the box Vision gives for a range of the text.
    private static func reading(
        _ string: String, box: CGRect, in rect: CGRect, wordBox: @escaping @Sendable (Range<String.Index>) -> CGRect?
    ) -> RecognitionTiles.Reading {
        let text = string.replacingOccurrences(of: "\n", with: " ")
        let box = frameRect(box, in: rect)
        return RecognitionTiles.Reading(text: text, box: box) { pieces(of: string, wordBox: wordBox, in: rect) ?? [RecognitionTiles.Piece(text: text, box: box, followsSpace: false)] }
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
    private static func pieces(of string: String, wordBox: (Range<String.Index>) -> CGRect?, in rect: CGRect) -> [RecognitionTiles.Piece]? {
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
            guard let wordBox = wordBox(index..<end), !wordBox.isEmpty else {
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

/// The scripts of characters, as far as reading needs to tell them apart.
nonisolated enum Script {
    /// Chinese characters (the unified ideographs and their extension A, the compatibility
    /// ideographs) and the two kana.
    static func isHanOrKana(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
            || (0x4E00...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
    }

    static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        (0x1100...0x11FF).contains(scalar.value) || (0x3130...0x318F).contains(scalar.value) || (0xAC00...0xD7AF).contains(scalar.value)
    }

    /// A letter of any script but Latin (the blocks from Basic Latin to IPA Extensions,
    /// Latin Extended Additional, C, D and E, and the fullwidth forms).
    static func isLetterOutsideLatin(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.properties.isAlphabetic else { return false }
        let latin: [ClosedRange<UInt32>] = [0x0000...0x02AF, 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F, 0xFF00...0xFFEF]
        return !latin.contains { $0.contains(scalar.value) }
    }
}

/// Carries a pixel buffer that is only ever read across a concurrency boundary.
private nonisolated struct UnsafeBuffer: @unchecked Sendable {
    let value: CVPixelBuffer
}

/// A line Vision read, which it does not change once given.
private nonisolated struct Recognized: @unchecked Sendable {
    let value: VNRecognizedText
}
