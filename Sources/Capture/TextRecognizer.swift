import CoreText
import CoreVideo
import Foundation
import Synchronization
import Vision

/// Reads the text of frames for `TextIndexer`.
nonisolated protocol TextReader: Sendable {
    /// What the text it reads is made by: the reader and the version of how it is set. The
    /// library reads every frame again when it changes (`Library.prepareText(for:)`).
    var provenance: String { get }
    /// Gets ready before the first frame and again after a service error.
    func prepare() async throws
    /// A serial request boundary at which the caller can service a capture.
    typealias Checkpoint = @Sendable () async throws -> Void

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
    ///   - checkpoint: Called outside each serial request's deadline. A captured frame has none.
    func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) async throws -> FrameText
}

/// The text a reader read in a frame, and what it keeps of the frame to read the next one of
/// the same display.
nonisolated struct FrameText: Sendable {
    /// The lines of the whole frame, whatever part of it was read again.
    let content: FrameContent
    /// The reader's own record of the frame, given back to it with the next frame.
    let record: (any Sendable)?
    /// False for an image handled entirely by reusing unchanged lines or skipping blank tiles.
    var usedModel = true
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
///   (`read(_:with:after:noise:order:limit:checkpoint:)`).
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

    func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint? = nil) async throws -> FrameText {
        // If a parallel request was abandoned, a serial frame can still start. A raise
        // during that frame must not send its remaining tiles to the busy reader.
        let order: Order? = limit.hasWorkInFlight(inParallel: true) ? .oneAfterAnother : nil
        return try await Self.read(pixelBuffer, with: Self.passes, after: earlier?.record as? Record, noise: noise, order: order, limit: limit, checkpoint: checkpoint)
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
    /// not read at all (`read(_:with:after:noise:order:limit:checkpoint:)`).
    struct Passes: Sendable {
        /// The languages to expect in each reading.
        let first: [Locale.Language]
        let second: [Locale.Language]?
    }

    /// A request to read every script, with `languages` as the languages to expect.
    private static func request(languages: [Locale.Language]) throws -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeight = 0
        request.recognitionLanguages = try supportedLanguages.withLock { cache in
            try cache.identifiers(for: languages) { try request.supportedRecognitionLanguages() }
        }
        return request
    }

    /// A failed language lookup must not leave later requests reading with no language preferences.
    struct SupportedLanguages {
        private var known: [String]?

        mutating func identifiers(for languages: [Locale.Language], _ discover: () throws -> [String]) throws -> [String] {
            let supported = try known ?? discover()
            let found = languages.compactMap { language in supported.first { Locale.Language(identifier: $0) == language } }
            guard found.count == languages.count else {
                known = nil
                throw CocoaError(.featureUnsupported)
            }
            known = supported
            return found
        }
    }

    private static let supportedLanguages = Mutex(SupportedLanguages())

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
        return try await leftovers.whileReading {
            try await withTaskExecutorPreference(thread) {
                try await withTaskPriorityEscalationHandler {
                    // A request can pass its deadline waiting behind another on this thread.
                    try Task.checkCancellation()
                    let request = try Self.request(languages: languages)
                    // Vision's origin is the bottom-left corner.
                    if !whole { request.regionOfInterest = CGRect(x: part.minX, y: 1 - part.maxY, width: part.width, height: part.height) }
                    try handler.perform([request])
                    return (request.results ?? []).compactMap { reading(of: $0, in: part) }
                } onPriorityEscalated: { _, priority in
                    thread.raise(to: priority)
                }
            }
        }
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
        let supported = request.supportedRecognitionLanguages
        guard languages.allSatisfy(supported.contains) else { throw CocoaError(.featureUnsupported) }
        request.recognitionLanguages = languages
        // Vision's origin is the bottom-left corner.
        if !whole { request.regionOfInterest = NormalizedRect(x: part.minX, y: 1 - part.maxY, width: part.width, height: part.height) }
        let observations = try await leftovers.whileReading { [request] in
            // A request can pass its deadline waiting for a clearing.
            try Task.checkCancellation()
            return try await Task { try await request.perform(on: buffer.value) }.value
        }
        return observations.compactMap { reading(of: $0, in: part) }
    }

    /// The lines Vision reads in the part `part` of `buffer`, with the API for `order`.
    private static func perform(_ languages: [Locale.Language], in part: CGRect, whole: Bool, of buffer: UnsafeBuffer, order: Order) async throws -> [RecognitionTiles.Reading] {
        switch order {
        case .oneAfterAnother: try await perform(languages, in: part, whole: whole, with: VNImageRequestHandler(cvPixelBuffer: buffer.value))
        case .atOnce: try await perform(languages, in: part, whole: whole, of: buffer)
        }
    }

    /// Finish each request before yielding. Its timer covers Vision alone.
    private struct Requests: Sendable {
        let limit: TimeLimit.Bound
        let checkpoint: Checkpoint?

        func read(
            _ languages: [Locale.Language], in part: CGRect, whole: Bool, of buffer: UnsafeBuffer, order: Order?, atlas: RegionAtlas? = nil
        ) async throws -> [RecognitionTiles.Reading] {
            if let checkpoint, (order ?? Order(Task.currentPriority)) == .oneAfterAnother {
                try await checkpoint()
                try Task.checkCancellation()
            }
            // Keep no atlas pictures across a handoff. A serial read
            // only needs the picture of the request about to start.
            let image: UnsafeBuffer
            if let atlas {
                guard let picture = atlas.picture(of: buffer.value) else { throw PictureFailed() }
                image = UnsafeBuffer(value: picture)
            } else {
                image = buffer
            }
            // A search can raise the task during a capture. A forced
            // serial read still has to stay off the busy parallel reader.
            let order = order ?? Order(Task.currentPriority)
            return try await limit.run(inParallel: order == .atOnce) {
                try await perform(languages, in: part, whole: whole, of: image, order: order)
            }
        }
    }

    /// The thread the request-handler API's requests wait on (`perform`). One is enough:
    /// Vision does that API's requests one at a time (six tiles asked for at once on six
    /// threads took as long as one after another).
    private static let thread = QueueTaskExecutor(label: "Capture.TextRecognizer")

    /// Clears what the request-handler API leaves in memory, while no request of either API runs.
    private static let leftovers = VisionLeftovers(clock: ContinuousClock(), clear: VisionLeftovers.releaseVisionsReaders)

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

    /// How many times a request runs Vision's text detector on the Neural Engine, for a picture
    /// of `width` by `height` pixels read whole at the accurate level with no smallest text
    /// height, counted on macOS 27: once up to about 256 by 128, three times up to about 768 by
    /// 384, seven times up to about 1024 by 512, and ten times up to the largest tile. The
    /// detector's runs are most of what reading costs, so a frame is read in as few pictures as
    /// its changes fit in, and whole when that runs Vision no more often.
    static func detectorInferences(width: Double, height: Double) -> Double {
        let area = width * height
        return area <= 33_000 ? 1 : area <= 300_000 ? 3 : area <= 530_000 ? 7 : 10
    }

    /// How many lines Vision's recognizer reads in one run, counted on macOS 27.
    static let linesPerInference = 4.0

    /// A part of the frame to read: `region` is read, in `tiles`, and of what is read there only
    /// the lines that lie mostly in `core` are taken; they stand for every earlier line in it.
    /// The core is what changed, grown to whole lines; what is read around it is context. Both
    /// are in pixels with a top-left origin; the region is on even pixels (`RegionAtlas`).
    struct Part {
        let core: CGRect
        let region: CGRect
        let tiles: RecognitionTiles
        /// For each tile, whether its pixels are all of one color (`PixelUniformity`): Vision
        /// finds no line there, so it is not read.
        let blank: [Bool]

        init(core: CGRect, region: CGRect, of buffer: CVPixelBuffer) {
            self.core = core
            self.region = region
            tiles = RecognitionTiles(pixelWidth: CVPixelBufferGetWidth(buffer), pixelHeight: CVPixelBufferGetHeight(buffer), region: region)
            blank = PixelUniformity.isUniform(tiles.tiles.map(\.rect), of: buffer)
        }
    }

    /// What to read of a frame: its parts, and the earlier lines kept, where they now stand.
    struct Plan {
        let parts: [Part]
        let kept: [FrameContent.Line]
        /// Whether the frame is read whole: its one part is the frame.
        let isWhole: Bool
    }

    /// The lines of a picture, read with `passes`, in tiles where it is larger than Vision
    /// reads well whole (`RecognitionTiles`).
    ///
    /// A frame read after `earlier`, of the same size, is read only where it differs from it
    /// (`FrameDamage`, within `noise`): a line whose pixels are the same, where it was or moved
    /// by a scroll, keeps what was read of it, and the rest is read in parts, each grown to the
    /// whole lines it touches and read with a margin around it (`parts(of:after:noise:)`).
    /// Parts that fit in one tile are copied side by side into as few pictures as hold them
    /// (`RegionAtlas`) and read together. Otherwise, and when the parts would run Vision as
    /// often as the frame, the frame is read whole.
    ///
    /// The tiles of every part are read in `order`, or, when it is `nil`, in the order for the
    /// priority of the task that asks, which is looked at again before each tile: a frame
    /// raised while it is read has the tiles still to be read read at once. A tile whose pixels
    /// are all of one color (`PixelUniformity`) is not read: Vision finds no line in it. Each
    /// request has `limit` to finish in.
    static func read(
        _ pixelBuffer: CVReadOnlyPixelBuffer, with passes: Passes, after earlier: Record?, noise: UInt8, order: Order? = nil,
        limit: TimeLimit.Bound, checkpoint: Checkpoint? = nil
    ) async throws -> FrameText {
        // Vision only reads the buffer, which nothing mutates once it has been captured.
        try Task.checkCancellation()
        let buffer = pixelBuffer.withUnsafeBuffer { UnsafeBuffer(value: $0) }
        let width = CVPixelBufferGetWidth(buffer.value), height = CVPixelBufferGetHeight(buffer.value)
        let plan = plan(of: buffer.value, after: earlier, noise: noise)
        let parts = plan.parts
        let isWholeImage = plan.isWhole && parts[0].tiles.tiles.count == 1
        // Every tile of every part that is not blank, as one list.
        let tiles = parts.indices.flatMap { part in
            parts[part].tiles.tiles.indices.filter { !parts[part].blank[$0] }.map { (part: part, rect: parts[part].tiles.tiles[$0].rect, tile: $0) }
        }
        // Schedule the individual tiles and the atlas pass in one list. A
        // serial read then has only one request in flight. A raise can start
        // the remaining tiles and the atlas pass together at the next turn.
        let together = plan.isWhole ? [] : tiles.indices.filter { parts[tiles[$0].part].tiles.tiles.count == 1 }
        let alone = tiles.indices.filter { !together.contains($0) }
        let requests = Requests(limit: limit, checkpoint: checkpoint)
        let count = alone.count + (together.isEmpty ? 0 : 1)
        let groups = try await inOrder(count, order: order) { item, order in
            if item == alone.count {
                let regions = together.map { parts[tiles[$0].part].region }
                return try await read(regions, of: buffer, with: passes, order: order, requests: requests)
            }
            return [try await read(tiles[alone[item]].rect, with: passes) { languages, rect in
                try await requests.read(languages, in: rect, whole: isWholeImage, of: buffer, order: order)
            }]
        }
        var readings = parts.map { [[RecognitionTiles.Reading]](repeating: [], count: $0.tiles.tiles.count) }
        for (index, tileReadings) in zip(alone + together, groups.joined()) {
            readings[tiles[index].part][tiles[index].tile] = tileReadings
        }
        try Task.checkCancellation()
        let size = CGSize(width: width, height: height)
        var lines = Self.lines(
            kept: plan.kept, cores: parts.map { $0.core.scaled(by: size, inverse: true) },
            read: parts.indices.map { parts[$0].tiles.lines(from: readings[$0]) }, size: size
        )
        lines.sort { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }
        return FrameText(content: FrameContent(lines: lines), record: Record(pixels: buffer.value, lines: lines), usedModel: !tiles.isEmpty)
    }

    /// The lines of a frame: the earlier lines `kept`, and of the lines each part read (`read`,
    /// in the order of `cores`, unit rectangles), those that the cores hold most of.
    ///
    /// A kept line that lies mostly in the cores is replaced. A line read that lies mostly in a
    /// kept line is that line read again, at a part's edge, and is left out. A line that crosses
    /// into a core can take in kept lines beside it (more than half of each is inside it).
    /// It replaces them when most of it lies in the cores and those lines together.
    /// The cores do not meet, so a line across two cores is held by both together.
    /// A line two parts read is taken once, from the part whose core holds most of it.
    static func lines(kept: [FrameContent.Line], cores: [CGRect], read: [[FrameContent.Line]], size: CGSize) -> [FrameContent.Line] {
        func inCores(_ box: CGRect) -> Double { cores.reduce(0) { $0 + share(of: box, in: $1) } }
        var staying = kept.filter { inCores($0.box) <= 0.5 }
        // Two pixels of slack: the same line read again can stand a pixel off.
        let slack = CGSize(width: 2 / size.width, height: 2 / size.height)
        var taken: [(line: FrameContent.Line, part: Int, held: Double, replaces: [Int])] = []
        for (part, partLines) in read.enumerated() {
            for line in partLines {
                // The margin alone can read two unchanged lines as one. Only a line that
                // overlaps a core can replace earlier text.
                let covered = inCores(line.box)
                guard covered > 0 else { continue }
                guard !staying.contains(where: { share(of: line.box, in: $0.box.insetBy(dx: -slack.width, dy: -slack.height)) > 0.5 }) else { continue }
                let replaces = staying.indices.filter { share(of: staying[$0].box, in: line.box) > 0.5 }
                let held = covered + replaces.reduce(0) { $0 + share(of: line.box, in: staying[$1].box) }
                guard held > 0.5 else { continue }
                taken.append((line, part, share(of: line.box, in: cores[part]), replaces))
            }
        }
        func isSameLine(_ a: CGRect, _ b: CGRect) -> Bool {
            let shared = a.intersection(b)
            return !shared.isNull && shared.width * shared.height > min(a.width * a.height, b.width * b.height) / 2
        }
        // Only distinct parts can compete for a line. A single part can hold the entire frame.
        let chosen = taken.indices.filter { index in
            read.count == 1 || !taken.indices.contains { other in
                other != index && taken[other].part != taken[index].part && isSameLine(taken[other].line.box, taken[index].line.box)
                    && (taken[other].held, -taken[other].part) > (taken[index].held, -taken[index].part)
            }
        }
        let replaced = Set(chosen.flatMap { taken[$0].replaces })
        staying = staying.indices.filter { !replaced.contains($0) }.map { staying[$0] }
        return staying + chosen.map { taken[$0].line }
    }

    /// A picture of regions of a frame could not be made.
    struct PictureFailed: LocalizedError {
        var errorDescription: String? { "A picture of the regions of a frame to read could not be made" }
    }

    /// The lines of each of `regions` of `buffer` (in pixels, each within one tile), read with
    /// `passes` in atlases (`RegionAtlas`): first all together, then again together those whose
    /// first reading could have misread. The atlases are read in `order`, or in the order for
    /// the task's priority.
    private static func read(
        _ regions: [CGRect], of buffer: UnsafeBuffer, with passes: Passes, order: Order?, requests: Requests
    ) async throws -> [[RecognitionTiles.Reading]] {
        let first = try await read(regions, of: buffer, languages: passes.first, order: order, requests: requests)
        guard let languages = passes.second else { return first }
        let doubtful = regions.indices.filter { needsSecondReading(first[$0]) }
        var readings = first
        for (index, second) in zip(doubtful, try await read(doubtful.map { regions[$0] }, of: buffer, languages: languages, order: order, requests: requests)) {
            readings[index] = chosen(first: first[index], second: second)
        }
        return readings
    }

    /// The lines of each of `regions` of `buffer`, read once with `languages` in atlases. A line
    /// read across a gutter, which joined the text of two regions, is not taken: each region
    /// it touched is read again alone.
    private static func read(
        _ regions: [CGRect], of buffer: UnsafeBuffer, languages: [Locale.Language], order: Order?, requests: Requests
    ) async throws -> [[RecognitionTiles.Reading]] {
        let width = CVPixelBufferGetWidth(buffer.value), height = CVPixelBufferGetHeight(buffer.value)
        let atlases = RegionAtlas.atlases(of: regions)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let atlasReadings = try await inOrder(atlases.count, order: order) { index, order in
            try await requests.read(languages, in: unit, whole: true, of: buffer, order: order, atlas: atlases[index])
        }
        // Each line read goes back to the region it was read in, where that stands in the frame.
        var readings = [[RecognitionTiles.Reading]](repeating: [], count: regions.count)
        var apart = Set<Int>()
        for (atlas, atlasLines) in zip(atlases, atlasReadings) {
            for line in atlasLines {
                let placements = atlas.placements(of: line.box)
                guard placements.count == 1, let placement = placements.first else {
                    apart.formUnion(placements.map(\.index))
                    continue
                }
                @Sendable func moved(_ box: CGRect) -> CGRect { atlas.frameBox(of: box, in: placement, frameWidth: width, frameHeight: height) }
                let pieces = line.pieces
                readings[placement.index].append(RecognitionTiles.Reading(text: line.text, box: moved(line.box)) {
                    pieces().map { RecognitionTiles.Piece(text: $0.text, box: moved($0.box), followsSpace: $0.followsSpace) }
                })
            }
        }
        let again = apart.sorted()
        for (index, regionReadings) in zip(again, try await inOrder(again.count, order: order) { item, order in
            try await read([regions[again[item]]], of: buffer, languages: languages, order: order, requests: requests)[0]
        }) {
            readings[index] = regionReadings
        }
        return readings
    }

    /// The results of `count` requests made by `request`, in `order`, or, when it is `nil`, in
    /// the order for the priority of the task that asks, looked at again before each request:
    /// work raised while it is done has the requests still to be made made at once.
    /// Keep a serial caller's nil order so nested work can also respond to a raise.
    private static func inOrder<Value: Sendable>(
        _ count: Int, order: Order?, _ request: @escaping @Sendable (Int, Order?) async throws -> Value
    ) async throws -> [Value] {
        var results = [Value?](repeating: nil, count: count)
        while let next = results.firstIndex(where: { $0 == nil }) {
            switch order ?? Order(Task.currentPriority) {
            case .oneAfterAnother:
                results[next] = try await request(next, order)
            case .atOnce:
                let pending = results.indices.filter { results[$0] == nil }
                try await withThrowingTaskGroup(of: (Int, Value).self) { group in
                    for index in pending {
                        group.addTask { (index, try await request(index, .atOnce)) }
                    }
                    for try await (index, value) in group { results[index] = value }
                }
            }
        }
        return results.map { $0! }
    }

    /// What to read of `buffer` after `earlier`: the parts that changed and the earlier lines
    /// that are kept, moved where they now stand; or the whole frame, when there is no earlier
    /// one, it cannot be compared with it, or its parts would run Vision as often as the whole.
    ///
    /// A part's core is a change, to the pixel, grown to whole lines: to the kept lines new
    /// text beside it could belong to, then to every kept line it cuts. Parts whose regions,
    /// with their margins, meet are one only where one region reads no more pixels than the
    /// two: a change in one column of a page does not read the next column again.
    static func plan(of buffer: CVPixelBuffer, after earlier: Record?, noise: UInt8) -> Plan {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let size = CGSize(width: width, height: height), frame = CGRect(origin: .zero, size: size)
        let whole = Plan(parts: [Part(core: frame, region: frame, of: buffer)], kept: [], isWhole: true)
        guard let earlier else { return whole }
        let earlierBoxes = earlier.lines.map { $0.box.scaled(by: size) }
        guard let damage = FrameDamage(from: earlier.pixels, to: buffer, lines: earlierBoxes, tolerance: noise) else { return whole }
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
        guard !cores.isEmpty else { return Plan(parts: [], kept: keptLines, isWhole: false) }
        // New text beside a kept line can be read as part of it, so a change takes in the kept
        // lines on its rows within the widest gap inside a line; once, so that a row of icons
        // does not take in a whole toolbar.
        cores = cores.map { core in
            kept.filter { core.intersects($0.insetBy(dx: -joinGap * $0.height, dy: $0.height / 4)) }.reduce(core) { $0.union($1) }
        }
        // A core holds whole lines: it grows to every kept line it cuts, through the middle half
        // of its height, since the boxes of two lines of a paragraph overlap by a pixel or two.
        func region(_ core: CGRect) -> CGRect { core.insetBy(dx: -margin, dy: -margin).evenPixels.intersection(frame) }
        func area(_ rect: CGRect) -> Double { rect.isNull ? 0 : rect.width * rect.height }
        var settled = false
        while !settled {
            settled = true
            cores = joined(cores, within: 0) { _, _ in true }
            for index in cores.indices {
                for line in kept where cores[index].intersects(line.insetBy(dx: 0, dy: line.height / 4)) && !cores[index].contains(line) {
                    // Whole pixels, so that a core that took in a line holds it.
                    let grown = cores[index].union(line).integral
                    if grown != cores[index] {
                        cores[index] = grown
                        settled = false
                    }
                }
            }
            guard settled else { continue }
            // Two cores whose regions meet are one where that reads no more pixels.
            let count = cores.count
            cores = joined(cores, within: margin) { first, other in
                let a = region(first), b = region(other)
                // Read apart, the pixels the two regions share are read twice.
                return area(a.union(b)) <= area(a) + area(b)
            }
            settled = cores.count == count
        }
        cores = cores.map { $0.intersection(frame).integral }.filter { !$0.isEmpty }
        let parts = cores.map { Part(core: $0, region: region($0), of: buffer) }
        // What the parts would run Vision, request by request: the detector by the size of each
        // atlas and each tile of a larger part, and the recognizer for the earlier lines in it;
        // a blank tile is not read.
        func inferences(_ size: CGSize, holding regions: [CGRect]) -> Double {
            let lines = regions.reduce(0) { sum, region in sum + earlierBoxes.count { region.intersects($0) } }
            return detectorInferences(width: size.width, height: size.height) + (Double(lines) / linesPerInference).rounded(.up)
        }
        func inferences(_ part: Part) -> Double {
            part.tiles.tiles.indices.filter { !part.blank[$0] }.reduce(0) { sum, tile in
                let rect = part.tiles.tiles[tile].rect.scaled(by: size)
                return sum + inferences(rect.size, holding: [rect])
            }
        }
        let partInferences = RegionAtlas.atlases(of: parts.filter { $0.tiles.tiles.count == 1 && !$0.blank[0] }.map(\.region)).reduce(0) { sum, atlas in
            sum + inferences(CGSize(width: atlas.pixelWidth, height: atlas.pixelHeight), holding: atlas.placements.map(\.region))
        } + parts.filter { $0.tiles.tiles.count > 1 }.reduce(0) { $0 + inferences($1) }
        return partInferences < inferences(whole.parts[0]) ? Plan(parts: parts, kept: keptLines, isWhole: false) : whole
    }

    /// Rectangles that, grown by `reach` on every side, meet and that `joins` takes as one, as
    /// one, until no two are. A sweep along x: the rectangles in order of their left edges,
    /// each compared only with those that start before it ends, so that the thousands of
    /// boxes of a large change are joined in about the time it takes to sort them. A join
    /// takes in the second rectangle at once, and the union is compared with the rest.
    private static func joined(_ rects: [CGRect], within reach: Double, when joins: (CGRect, CGRect) -> Bool) -> [CGRect] {
        var rects = rects.sorted { $0.minX < $1.minX }
        var again = true
        while again {
            again = false
            var gone = [Bool](repeating: false, count: rects.count)
            for first in rects.indices where !gone[first] {
                var other = first + 1
                // The union's left edge stays the first's, as the others start no further left.
                while other < rects.count, rects[other].minX - reach < rects[first].maxX + reach {
                    if !gone[other], rects[first].insetBy(dx: -reach, dy: -reach).intersects(rects[other].insetBy(dx: -reach, dy: -reach)), joins(rects[first], rects[other]) {
                        rects[first] = rects[first].union(rects[other])
                        gone[other] = true
                        again = true
                    }
                    other += 1
                }
            }
            rects = rects.indices.filter { !gone[$0] }.map { rects[$0] }
        }
        return rects
    }

    /// The share of `a` that lies in `b`.
    private static func share(of a: CGRect, in b: CGRect) -> Double {
        let shared = a.intersection(b)
        // In unit coordinates, adding an origin and a length can put a shared edge
        // a rounding step past the same edge scaled directly.
        guard shared.width > .ulpOfOne, shared.height > .ulpOfOne else { return 0 }
        return shared.width * shared.height / (a.width * a.height)
    }

    /// The lines of one tile, read once or twice (`Passes`) with `perform`.
    private static func read(
        _ rect: CGRect, with passes: Passes, perform: @Sendable ([Locale.Language], CGRect) async throws -> [RecognitionTiles.Reading]
    ) async throws -> [RecognitionTiles.Reading] {
        let first = try await perform(passes.first, rect)
        guard let second = passes.second, needsSecondReading(first) else { return first }
        return chosen(first: first, second: try await perform(second, rect))
    }

    /// Whether a first reading could have misread (`Passes`): it found no line, or a letter
    /// outside the Latin script.
    private static func needsSecondReading(_ first: [RecognitionTiles.Reading]) -> Bool {
        first.isEmpty || first.contains { $0.text.unicodeScalars.contains(where: Script.isLetterOutsideLatin) }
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
