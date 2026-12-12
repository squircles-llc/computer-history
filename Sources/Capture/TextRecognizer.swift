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
    ///   - limit: How long each request to read may take: past it the reading fails with
    ///     `TimeLimit.Exceeded`.
    func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound) async throws -> FrameText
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
///   (`Order`). Of a frame read after another of the same display only what changed is read
///   again (`FrameDamage`), and a tile of one color is not read
///   (`read(_:with:after:noise:order:limit:)`).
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

    /// The version of how frames are read here, in `provenance`. A change that would store
    /// another kind of text, or text less right, raises it, and every frame is read again; a
    /// change that reads text of the same kind and accuracy at another cost does not.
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

    func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound) async throws -> FrameText {
        try await Self.read(pixelBuffer, with: Self.passes, after: earlier?.record as? Record, noise: noise, limit: limit)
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
    /// not read at all (`read(_:with:after:noise:order:limit:)`).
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

    /// What is kept of a frame to read the next one: its pixels and its lines.
    struct Record: @unchecked Sendable {
        /// Only ever read, as the frame it was captured as.
        let pixels: CVPixelBuffer
        let lines: [FrameContent.Line]
    }

    /// How far around a part to read again, in pixels, the frame is read with it, as context.
    /// Measured on drawn pages of twelve scripts: a line read alone with 64 pixels or more
    /// above and below it was lost no more often than in a reading of the whole frame; with
    /// 32 or less, lines of Russian, Arabic and Hindi were lost.
    static let margin = 64.0
    /// How far beside a line, in its heights, new text can stand for Vision to read both as
    /// one line: the widest gap inside one line in the readings of 28 recorded 5K frames
    /// (87,347 gaps) was 2.25 heights.
    static let joinGap = 2.5
    /// What a request costs, in milliseconds of processor at background priority, measured on
    /// recorded 5K frames: a fixed part, a part for each million pixels and a part for each
    /// line read. Parts are read as one when that costs less, and the frame is read whole
    /// when that costs no more than its parts.
    static let requestCost = 12.0, megapixelCost = 8.0, lineCost = 7.0

    /// A part of the frame to read: `region` is read, and of what is read there only the
    /// lines that lie mostly in one of `cores` are taken; they stand for every earlier line in
    /// it. The cores are what changed, grown to whole lines; a region can hold several, when
    /// one request for them costs less, and what it reads between them is context only.
    private struct Part {
        let cores: [CGRect]
        let tiles: RecognitionTiles
    }

    /// The lines of a picture, read with `passes`, in tiles where it is larger than Vision
    /// reads well whole (`RecognitionTiles`).
    ///
    /// A frame read after `earlier`, of the same size, is read only where it differs from it
    /// (`FrameDamage`, within `noise`): a line whose pixels are the same, where it was or moved
    /// by a scroll, keeps what was read of it, and the rest is read in parts, each grown to the
    /// whole lines it touches and read with a margin around it (`parts(of:after:noise:)`).
    /// Otherwise, and when the parts cost as much as the frame, the frame is read whole.
    ///
    /// The tiles of every part are read in `order`, or, when it is `nil`, in the order for the
    /// priority of the task that asks, which is looked at again before each tile: a frame
    /// raised while it is read has the tiles still to be read read at once. A tile whose pixels
    /// are all of one color (`PixelUniformity`) is not read: Vision finds no line in it. Each
    /// request has `limit` to finish in.
    static func read(
        _ pixelBuffer: CVReadOnlyPixelBuffer, with passes: Passes, after earlier: Record?, noise: UInt8, order: Order? = nil,
        limit: TimeLimit.Bound
    ) async throws -> FrameText {
        // Vision only reads the buffer, which nothing mutates once it has been captured.
        try Task.checkCancellation()
        let buffer = pixelBuffer.withUnsafeBuffer { UnsafeBuffer(value: $0) }
        let width = CVPixelBufferGetWidth(buffer.value), height = CVPixelBufferGetHeight(buffer.value)
        let whole = RecognitionTiles(pixelWidth: width, pixelHeight: height)
        let (parts, kept) = earlier.flatMap { parts(of: buffer.value, after: $0, noise: noise) }
            ?? ([Part(cores: [CGRect(x: 0, y: 0, width: width, height: height)], tiles: whole)], [])
        let isWholeImage = whole.tiles.count == 1 && parts.count == 1 && parts[0].tiles.bounds == CGRect(x: 0, y: 0, width: 1, height: 1)
        // Every tile of every part, as one list.
        let tiles = parts.indices.flatMap { part in parts[part].tiles.tiles.map { (part: part, rect: $0.rect) } }
        var readings = [[RecognitionTiles.Reading]?](repeating: nil, count: tiles.count)
        for (index, isUniform) in zip(tiles.indices, PixelUniformity.isUniform(tiles.map(\.rect), of: buffer.value)) where isUniform {
            readings[index] = []
        }
        while let next = readings.firstIndex(where: { $0 == nil }) {
            switch order ?? Order(Task.currentPriority) {
            case .oneAfterAnother:
                readings[next] = try await read(tiles[next].rect, with: passes) { languages, rect in
                    try await limit.run { try await perform(languages, in: rect, whole: isWholeImage, with: VNImageRequestHandler(cvPixelBuffer: buffer.value)) }
                }
            case .atOnce:
                let pending = readings.indices.filter { readings[$0] == nil }
                try await withThrowingTaskGroup(of: (Int, [RecognitionTiles.Reading]).self) { group in
                    for index in pending {
                        group.addTask {
                            (index, try await read(tiles[index].rect, with: passes) { languages, rect in
                                try await limit.run { try await perform(languages, in: rect, whole: isWholeImage, of: buffer) }
                            })
                        }
                    }
                    for try await (index, tileReadings) in group { readings[index] = tileReadings }
                }
            }
        }
        try Task.checkCancellation()
        // The lines each part read in its cores take the place of the earlier lines there.
        let size = CGSize(width: width, height: height)
        var lines = kept
        for (index, part) in parts.enumerated() {
            let partReadings = tiles.indices.filter { tiles[$0].part == index }.map { readings[$0] ?? [] }
            // The cores of a part do not meet, so a line's share in them is the sum of its shares.
            let cores = part.cores.map { $0.scaled(by: size, inverse: true) }
            func isInCore(_ box: CGRect) -> Bool { cores.reduce(0) { $0 + share(of: box, in: $1) } > 0.5 }
            lines.removeAll { isInCore($0.box) }
            let staying = lines
            for line in part.tiles.lines(from: partReadings) where isInCore(line.box) {
                // What a part read of a kept line at its edge is that line again.
                guard !staying.contains(where: { share(of: line.box, in: $0.box.insetBy(dx: 2 / Double(width), dy: 2 / Double(height))) > 0.5 }) else { continue }
                lines.append(line)
            }
        }
        lines.sort { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }
        return FrameText(content: FrameContent(lines: lines), record: Record(pixels: buffer.value, lines: lines))
    }

    /// The parts of `buffer` to read after `earlier`, and the earlier lines that are kept,
    /// moved where they now stand; `nil` when the frame is to be read whole: it cannot be
    /// compared with the earlier one, or its parts cost as much as the whole.
    private static func parts(of buffer: CVPixelBuffer, after earlier: Record, noise: UInt8) -> (parts: [Part], kept: [FrameContent.Line])? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let size = CGSize(width: width, height: height), frame = CGRect(origin: .zero, size: size)
        let earlierBoxes = earlier.lines.map { $0.box.scaled(by: size) }
        guard let damage = FrameDamage(from: earlier.pixels, to: buffer, lines: earlierBoxes, tolerance: noise) else { return nil }
        // In pixels from here on.
        var kept: [CGRect] = [], keptLines: [FrameContent.Line] = []
        var cores = damage.changes
        for (index, fate) in damage.fates.enumerated() {
            let box = earlierBoxes[index]
            switch fate {
            case .inPlace:
                kept.append(box)
                keptLines.append(earlier.lines[index])
            case .moved:
                let moved = box.offsetBy(dx: 0, dy: Double(-damage.shift))
                kept.append(moved)
                keptLines.append(FrameContent.Line(text: earlier.lines[index].text, box: moved.scaled(by: size, inverse: true)))
            case .lost:
                // A line lost is read again where it stood, and where the move would have taken it.
                cores.append(box)
                if damage.shift != 0 {
                    let there = box.offsetBy(dx: 0, dy: Double(-damage.shift)).intersection(frame)
                    if !there.isNull { cores.append(there) }
                }
            }
        }
        guard !cores.isEmpty else { return ([], keptLines) }
        // A core holds whole lines: it grows to every kept line it touches, and to every kept
        // line that new text beside it could belong to. A line is touched in the middle half of
        // its height, since the boxes of two lines of a paragraph overlap by a pixel or two.
        func touches(_ core: CGRect, _ line: CGRect) -> Bool {
            core.intersects(line.insetBy(dx: -joinGap * line.height, dy: line.height / 4))
        }
        func cost(_ core: CGRect) -> Double {
            let region = core.insetBy(dx: -margin, dy: -margin)
            return requestCost + megapixelCost * region.width * region.height / 1e6 + lineCost * Double(kept.count { region.intersects($0) })
        }
        var settled = false
        while !settled {
            settled = true
            cores = merged(cores)
            for index in cores.indices {
                for line in kept where touches(cores[index], line) && !cores[index].contains(line) {
                    // Whole pixels, so that a core that took in a line holds it.
                    let grown = cores[index].union(line).integral
                    if grown != cores[index] {
                        cores[index] = grown
                        settled = false
                    }
                }
            }
        }
        cores = cores.map { $0.intersection(frame) }
        // Cores read together when one request costs less: each group takes in the one whose
        // joining saves most, while that saves anything. A kept line between them stays kept.
        let limit = Double(RecognitionTiles.sideLimit) - 2 * margin
        var groups = cores.map { (box: $0, cores: [$0]) }
        var joined = true
        while joined {
            joined = false
            var gone = [Bool](repeating: false, count: groups.count)
            var costs = groups.map { cost($0.box) }
            for first in groups.indices where !gone[first] {
                var best: (saved: Double, other: Int, union: CGRect, cost: Double)?
                for other in groups.indices where other > first && !gone[other] {
                    let union = groups[first].box.union(groups[other].box)
                    guard union.width <= limit, union.height <= limit else { continue }
                    let unionCost = cost(union), saved = costs[first] + costs[other] - unionCost
                    if saved > (best?.saved ?? 0) { best = (saved, other, union, unionCost) }
                }
                if let best {
                    groups[first] = (best.union, groups[first].cores + groups[best.other].cores)
                    costs[first] = best.cost
                    gone[best.other] = true
                    joined = true
                }
            }
            groups = groups.indices.filter { !gone[$0] }.map { groups[$0] }
        }
        let wholeCost = RecognitionTiles(pixelWidth: width, pixelHeight: height).tiles.reduce(0.0) {
            $0 + requestCost + megapixelCost * $1.rect.width * $1.rect.height * Double(width * height) / 1e6
        } + lineCost * Double(kept.count)
        guard groups.reduce(0.0, { $0 + cost($1.box) }) < wholeCost else { return nil }
        let parts = groups.map { group in
            let region = group.box.insetBy(dx: -margin, dy: -margin).intersection(frame).integral
            return Part(cores: group.cores, tiles: RecognitionTiles(pixelWidth: width, pixelHeight: height, region: region))
        }
        return (parts, keptLines)
    }

    /// Rectangles that meet, as one, until none meets another.
    private static func merged(_ rects: [CGRect]) -> [CGRect] {
        var out = rects, again = true
        while again {
            again = false
            var gone = [Bool](repeating: false, count: out.count)
            for first in out.indices where !gone[first] {
                for other in out.indices where other > first && !gone[other] && out[first].intersects(out[other]) {
                    out[first] = out[first].union(out[other])
                    gone[other] = true
                    again = true
                }
            }
            out = out.indices.filter { !gone[$0] }.map { out[$0] }
        }
        return out
    }

    /// The share of `a` that lies in `b`.
    private static func share(of a: CGRect, in b: CGRect) -> Double {
        let shared = a.intersection(b)
        return shared.isNull || a.width * a.height == 0 ? 0 : shared.width * shared.height / (a.width * a.height)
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

private nonisolated extension CGRect {
    /// A unit rectangle as a rectangle of `size`, or, `inverse`, one of `size` as a unit rectangle.
    func scaled(by size: CGSize, inverse: Bool = false) -> CGRect {
        let x = inverse ? 1 / size.width : size.width, y = inverse ? 1 / size.height : size.height
        return CGRect(x: minX * x, y: minY * y, width: width * x, height: height * y)
    }
}
