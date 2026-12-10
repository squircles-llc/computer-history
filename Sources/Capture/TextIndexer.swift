import CoreVideo
import OSLog
import Synchronization

/// Recognizes the text of captured frames in the background and stores it in the library.
///
/// Recognition is the most expensive step of capture, so it runs at low priority, one frame
/// at a time. When frames arrive faster than they can be read, new ones are skipped and
/// stay without text for the time being: the library keeps them as not read, and they are
/// read later from their chunks, a few at a time, while nothing new is waiting. A frame
/// whose reading failed or took too long is unfinished, and is read again after those.
actor TextIndexer {
    private struct Job: Sendable {
        let frameID: Int64
        let displayID: CGDirectDisplayID
        let pixelBuffer: CVReadOnlyPixelBuffer
        let frontWindow: CGRect?
    }

    private enum Command: Sendable {
        case index(Job, round: Int)
        case readWaitingFrames(limit: Int, round: Int)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// Frames waiting beyond this are skipped rather than queued without bound.
    private static let maximumPendingJobCount = 3
    /// A frame whose text takes longer than this to read is left unfinished, to be read
    /// again later, so that one pathological image or a busy Neural Engine cannot hold up
    /// the frames behind it. Recognition normally takes a tenth of a second. The time Vision
    /// takes to get its models ready is not counted: that is done before the first frame.
    static let recognitionTimeLimit: Duration = .seconds(10)

    private let library: Library
    /// Decodes stored frames, for reading the ones that were passed over.
    private let imageProvider: FrameImageProvider?
    private let commands: AsyncStream<Command>.Continuation
    private let pendingJobCount = Atomic<Int>(0)
    /// Raised when the frames that wait are given up: work asked for in an earlier round is not begun.
    private let round = Atomic<Int>(0)
    private let recognitionTimeLimit: Duration
    private var recognizer = TextRecognizer()
    /// The recognizer as it was last made ready, with the same languages.
    private var preparedRecognizer: TextRecognizer?
    /// The last reading stored per display. Consecutive frames often show the same text
    /// (a moving pointer, a playing video), and then share one reading.
    private var latestContent: [CGDirectDisplayID: (id: Int64, content: FrameContent)] = [:]
    private let logger = Logger(subsystem: "Capture", category: "TextIndexer")

    init(library: Library, imageProvider: FrameImageProvider? = nil, recognitionTimeLimit: Duration = TextIndexer.recognitionTimeLimit) {
        self.library = library
        self.imageProvider = imageProvider
        self.recognitionTimeLimit = recognitionTimeLimit
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                switch command {
                case .index(let job, let round):
                    await self?.index(job, round: round)
                case .readWaitingFrames(let limit, let round):
                    await self?.readWaitingFrames(limit: limit, round: round)
                case .drain(let continuation):
                    continuation.resume()
                }
            }
        }
    }

    /// - Parameters:
    ///   - frontWindow: The frontmost window as a unit rectangle of the frame, top-left
    ///     origin. Text inside it is told apart from text behind it.
    nonisolated func enqueue(
        frameID: Int64, displayID: CGDirectDisplayID, pixelBuffer: CVReadOnlyPixelBuffer,
        frontWindow: CGRect? = nil
    ) {
        guard pendingJobCount.load(ordering: .relaxed) < Self.maximumPendingJobCount else { return }
        pendingJobCount.add(1, ordering: .relaxed)
        commands.yield(.index(
            Job(frameID: frameID, displayID: displayID, pixelBuffer: pixelBuffer, frontWindow: frontWindow),
            round: round.load(ordering: .relaxed)
        ))
    }

    /// Reads up to `limit` stored frames that nobody has read yet, newest first. It stops
    /// as soon as a newly captured frame waits: those come first.
    nonisolated func readWaitingFrames(limit: Int) {
        commands.yield(.readWaitingFrames(limit: limit, round: round.load(ordering: .relaxed)))
    }

    /// Gives up the frames that wait to be read. They stay not read, and are read later
    /// from their chunks. The frame in work is finished; frames enqueued from here on are
    /// read as before. For when what waits must not hold up what comes next: quitting,
    /// or deleting the recordings.
    nonisolated func giveUpWaitingFrames() {
        round.add(1, ordering: .relaxed)
    }

    /// Returns once every frame enqueued so far has been recognized and stored, or given up.
    nonisolated func drain() async {
        await withCheckedContinuation { commands.yield(.drain($0)) }
    }

    func setUsesAdditionalLanguages(_ usesAdditionalLanguages: Bool) {
        recognizer.usesAdditionalLanguages = usesAdditionalLanguages
    }

    private func index(_ job: Job, round: Int) async {
        defer { pendingJobCount.subtract(1, ordering: .relaxed) }
        guard round == self.round.load(ordering: .relaxed) else { return }
        do {
            let recognized = try await recognize { try await $0.recognize(job.pixelBuffer) }
            guard !recognized.lines.isEmpty else {
                try await library.setTextState(.read, forFrame: job.frameID)
                return
            }
            let content = recognized.partitioned(byFrontWindow: job.frontWindow)
            if let latest = latestContent[job.displayID], latest.content.isSameScreen(as: content) {
                try await library.setReading(id: latest.id, forFrame: job.frameID)
            } else {
                let id = try await library.setReading(content.reading, forFrame: job.frameID)
                latestContent[job.displayID] = (id, content)
            }
        } catch let failure as RecognitionFailure {
            logger.notice("Could not read the text of a captured frame now: \(failure.localizedDescription)")
            try? await library.setTextState(.unfinished, forFrame: job.frameID)
        } catch {
            logger.error("Could not store the text of a captured frame: \(error.localizedDescription)")
        }
    }

    private func readWaitingFrames(limit: Int, round: Int) async {
        guard round == self.round.load(ordering: .relaxed), let imageProvider,
              let waiting = try? await library.framesAwaitingText(limit: limit) else { return }
        for item in waiting {
            guard pendingJobCount.load(ordering: .relaxed) == 0, round == self.round.load(ordering: .relaxed) else { return }
            let image: CGImage
            do {
                image = try await imageProvider.image(for: item.frame)
            } catch {
                logger.error("Could not decode a stored frame, whose text is given up on: \(error.localizedDescription)")
                try? await library.setTextState(.unreadable, forFrame: item.frame.id)
                continue
            }
            do {
                let recognized = try await recognize { try await $0.recognize(image) }
                guard !recognized.lines.isEmpty else {
                    try await library.setTextState(.read, forFrame: item.frame.id)
                    continue
                }
                // Where the window lay on the display is known only if the display is
                // still there; without it no line counts as the front window's.
                let display = CGDisplayBounds(item.displayID)
                let window = item.windowFrame.flatMap { display.isEmpty ? nil : CapturePipeline.unitRect(of: $0, in: display) }
                try await library.setReading(
                    recognized.partitioned(byFrontWindow: window).reading, forFrame: item.frame.id
                )
            } catch let failure as RecognitionFailure {
                // What fails for one frame fails for the next while the Mac is this busy:
                // the rest wait for the next batch.
                logger.notice("Could not read the text of a stored frame now: \(failure.localizedDescription)")
                try? await library.setTextState(.unfinished, forFrame: item.frame.id)
                return
            } catch {
                logger.error("Could not store the text of a stored frame: \(error.localizedDescription)")
            }
        }
    }

    /// Why the text of a frame was not read.
    private struct RecognitionFailure: LocalizedError {
        let reason: any Error
        var errorDescription: String? {
            reason is TimeLimit.Exceeded ? "it took longer than the time limit" : reason.localizedDescription
        }
    }

    /// Recognizes the text of a frame within the time limit, once the recognizer is ready.
    private func recognize(
        _ work: @escaping @Sendable (TextRecognizer) async throws -> FrameContent
    ) async throws(RecognitionFailure) -> FrameContent {
        let recognizer = recognizer
        do {
            if preparedRecognizer != recognizer {
                try await recognizer.prepare()
                preparedRecognizer = recognizer
            }
            return try await TimeLimit.run(recognitionTimeLimit) { try await work(recognizer) }
        } catch {
            throw RecognitionFailure(reason: error)
        }
    }
}

private nonisolated extension FrameContent {
    /// Whether two recognitions show the same text in the same places, allowing for jitter.
    func isSameScreen(as other: FrameContent) -> Bool {
        guard lines.count == other.lines.count else { return false }
        return zip(lines, other.lines).allSatisfy { line, otherLine in
            line.text == otherLine.text && line.isInFrontWindow == otherLine.isInFrontWindow
                && abs(line.box.minX - otherLine.box.minX) < 0.004
                && abs(line.box.minY - otherLine.box.minY) < 0.004
        }
    }
}
