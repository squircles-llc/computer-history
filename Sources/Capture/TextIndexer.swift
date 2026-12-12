import CoreVideo
import OSLog

/// Recognizes the text of captured frames in the background and stores it in the library.
///
/// Recognition is the most expensive step of capture, so it runs at background priority, one
/// frame at a time, the newest first (`FrameWorkQueue`). When frames arrive faster than they
/// can be read, the older ones are let go and stay without text for the time being: the
/// library keeps them as not read, and they are read later from their chunks. A frame whose
/// reading failed or took too long is unfinished, and is read again after those. Frames read
/// later are read a chunk at a time (`ChunkFrames`), the chunk of the newest first.
actor TextIndexer {
    private struct Job: Sendable {
        let frameID: Int64
        let displayID: CGDirectDisplayID
        let pixelBuffer: CVReadOnlyPixelBuffer
        let frontWindow: CGRect?
    }

    /// Only this many captured frames are held in memory for reading; older ones are let go.
    private static let maximumPendingJobCount = 3
    /// A frame one of whose requests to read takes longer than this is left unfinished, to be
    /// read again later, so that one pathological image or a busy Neural Engine cannot hold
    /// up the frames behind it. A request normally takes a tenth of a second. The limit is of
    /// one request, not of a frame: a frame is read in up to a dozen requests, and while other
    /// work keeps the Neural Engine busy each waits, so a limit on the whole frame failed
    /// frames whose every request was in time. The time Vision takes to get its models ready
    /// is not counted: that is done before the first frame.
    static let recognitionTimeLimit: Duration = .seconds(10)

    private let library: Library
    private let queue = FrameWorkQueue<Job>(maximumCapturedCount: TextIndexer.maximumPendingJobCount)
    private let recognitionTimeLimit: Duration
    /// Measures the time limit.
    private let clock: any Clock<Duration>
    private let reader: any TextReader
    /// Whether the reader is ready and the library's text is the reader's (`prepare()`).
    private var isPrepared = false
    /// The last reading stored per display. Consecutive frames often show the same text
    /// (a moving pointer, a playing video), and then share one reading.
    private var latestContent: [CGDirectDisplayID: FrameContent] = [:]
    /// What was read of the last captured frame of each display, from which the next is read:
    /// only what changed since is read again.
    private var latestReading: [CGDirectDisplayID: FrameText] = [:]
    private let logger = Logger(subsystem: "Capture", category: "TextIndexer")

    /// - Parameter reader: What reads the text: Vision's `TextRecognizer` in the app.
    init(
        library: Library, recognitionTimeLimit: Duration = TextIndexer.recognitionTimeLimit,
        clock: any Clock<Duration>, reader: any TextReader
    ) {
        self.library = library
        self.reader = reader
        self.recognitionTimeLimit = recognitionTimeLimit
        self.clock = clock
        queue.start(
            captured: { [weak self] job in await self?.index(job) },
            waiting: { [weak self] limit, since, shouldStop in
                await self?.readWaitingFrames(limit: limit, since: since, shouldStop: shouldStop) ?? .finished
            }
        )
    }

    /// - Parameters:
    ///   - frontWindow: The frontmost window as a unit rectangle of the frame, top-left
    ///     origin. Text inside it is told apart from text behind it.
    nonisolated func enqueue(
        frameID: Int64, displayID: CGDirectDisplayID, pixelBuffer: CVReadOnlyPixelBuffer,
        frontWindow: CGRect? = nil
    ) {
        queue.enqueue(Job(frameID: frameID, displayID: displayID, pixelBuffer: pixelBuffer, frontWindow: frontWindow))
    }

    /// Reads the stored frames whose text is still to be read, by chunk, newest first, between newly
    /// captured frames, until none is left. Returns `false` when it stopped before that:
    /// reading failed for a reason that is not the frame's, `shouldDefer` returned `true`,
    /// or the frames were given up.
    nonisolated func readWaitingFrames(shouldDefer: @escaping @Sendable () -> Bool = { false }) async -> Bool {
        await queue.doWaitingFrames(shouldDefer: shouldDefer)
    }

    /// Has the frames captured since `date` read at user-initiated priority until `lower()`, those
    /// that wait in the library too, for someone who looks for what was just recorded.
    /// Returns `true` once none of them waits in the library, `false` when that cannot be
    /// said: reading failed, the frames were given up, or the raise ended before.
    nonisolated func raise(since date: Date) async -> Bool {
        await queue.raise(since: date)
    }

    /// Ends the raise: frames are read at background priority again.
    nonisolated func lower() {
        queue.lower()
    }

    /// Gives up the frames that wait to be read, and stops reading the frame in work. They
    /// stay not read, and are read later from their chunks; frames enqueued from here on are
    /// read as before. For when what waits must not hold up what comes next: quitting,
    /// or deleting the recordings.
    nonisolated func giveUpWaitingFrames() {
        queue.giveUp()
    }

    /// Returns once every frame enqueued so far has been recognized and stored, or given up.
    nonisolated func drain() async {
        await queue.drain()
    }

    private func index(_ job: Job) async {
        do {
            let reading = try await recognize { [earlier = latestReading[job.displayID]] in
                try await $0.read(job.pixelBuffer, after: earlier, noise: 0, limit: $1)
            }
            latestReading[job.displayID] = reading
            let recognized = reading.content
            guard !recognized.lines.isEmpty else {
                try await library.setNoText(forFrame: job.frameID)
                return
            }
            let content = recognized.partitioned(byFrontWindow: job.frontWindow)
            if let latest = latestContent[job.displayID], latest.isSameScreen(as: content) {
                // The text kept for the screen before, found again by its hash: a row of it
                // may have been deleted, or be another's by now.
                try await library.setReading(latest.reading, forFrame: job.frameID)
            } else {
                try await library.setReading(content.reading, forFrame: job.frameID)
                latestContent[job.displayID] = content
            }
        } catch let failure as RecognitionFailure where failure.isCancellation {
            // Given up: the frame stays waiting, and is read later from its chunk.
        } catch let failure as RecognitionFailure {
            logger.notice("Could not read the text of a captured frame now: \(failure.localizedDescription)")
            try? await library.setTextState(.unfinished, forFrame: job.frameID)
        } catch {
            logger.error("Could not store the text of a captured frame: \(error.localizedDescription)")
        }
    }

    private func readWaitingFrames(limit: Int, since: Date?, shouldStop: @Sendable () -> Bool) async -> FrameWorkQueue<Job>.BatchOutcome {
        // The reader is made ready first: that is when frames read by another reader start to wait.
        do {
            try await prepare()
        } catch {
            logger.notice("Could not get ready to read the frames that wait: \(error.localizedDescription)")
            return .failed
        }
        let outcome = await readBatch(limit: limit, since: since, shouldStop: shouldStop)
        // The text that frames read again showed before goes once for the batch.
        do {
            try await library.deleteReplacedText()
        } catch {
            logger.error("Could not delete the text that frames read again showed before: \(error.localizedDescription)")
        }
        return outcome
    }

    /// Reads the frames of one chunk that wait in the library.
    private func readBatch(limit: Int, since: Date?, shouldStop: @Sendable () -> Bool) async -> FrameWorkQueue<Job>.BatchOutcome {
        let waiting: [FrameAwaitingText]
        do {
            waiting = try await library.framesAwaitingText(limit: limit, since: since)
        } catch {
            logger.error("Could not look up the frames whose text is to be read: \(error.localizedDescription)")
            return .failed
        }
        guard let chunk = waiting.first?.frame.chunkRelativePath else { return .finished }
        let items = Dictionary(uniqueKeysWithValues: waiting.map { ($0.frame.chunkIndex, $0) })
        let frames: ChunkFrames
        do {
            frames = try await ChunkFrames(waiting.map(\.frame.chunkIndex), ofChunkAt: library.location.chunkURL(relativePath: chunk))
        } catch {
            if Task.isCancelled { return .continuing }
            logger.error("Could not decode a stored chunk, whose frames' text is given up on: \(error.localizedDescription)")
            try? await library.setTextState(.unreadable, forFrames: waiting.map(\.frame.id), readFrom: chunk)
            return .continuing
        }
        // The frames of a chunk are of one display, in the order they were captured.
        var earlier: FrameText?
        while !shouldStop() {
            let next: (index: Int, pixelBuffer: CVReadOnlyPixelBuffer)?
            do {
                next = try await frames.next()
            } catch {
                if Task.isCancelled { return .continuing }
                logger.error("Could not decode a stored chunk, whose remaining frames' text is given up on: \(error.localizedDescription)")
                next = nil
            }
            guard let next, let item = items[next.index] else {
                // The file holds no more of the frames: they cannot be read.
                try? await library.setTextState(.unreadable, forFrames: frames.missing.compactMap { items[$0]?.frame.id }, readFrom: chunk)
                return .continuing
            }
            do {
                let reading = try await recognize { [earlier] in
                    try await $0.read(next.pixelBuffer, after: earlier, noise: ChunkFrames.decodingNoise, limit: $1)
                }
                earlier = reading
                let recognized = reading.content
                guard !recognized.lines.isEmpty else {
                    try await library.setNoText(forFrame: item.frame.id)
                    continue
                }
                // Where the window lay on the display is known only if the display is
                // still there; without it no line counts as the front window's.
                let display = item.frame.displayID.map(CGDisplayBounds) ?? .null
                let window = item.windowFrame.flatMap { display.isEmpty ? nil : CapturePipeline.unitRect(of: $0, in: display) }
                try await library.setReading(
                    recognized.partitioned(byFrontWindow: window).reading, forFrame: item.frame.id
                )
            } catch let failure as RecognitionFailure where failure.isCancellation {
                return .continuing
            } catch let failure as RecognitionFailure {
                logger.notice("Could not read the text of a stored frame now: \(failure.localizedDescription)")
                try? await library.setTextState(.unfinished, forFrame: item.frame.id)
                return .failed
            } catch {
                logger.error("Could not store the text of a stored frame: \(error.localizedDescription)")
                return .failed
            }
        }
        return .continuing
    }

    /// Why the text of a frame was not read.
    private struct RecognitionFailure: LocalizedError {
        let reason: any Error
        /// The work was given up, which says nothing about the frame.
        var isCancellation: Bool { reason is CancellationError }
        var errorDescription: String? {
            reason is TimeLimit.Exceeded ? "it took longer than the time limit" : reason.localizedDescription
        }
    }

    /// Has the reader get ready, without a time limit, and has the frames that another
    /// reader read wait to be read by this one, once.
    private func prepare() async throws {
        guard !isPrepared else { return }
        try await reader.prepare()
        try await library.prepareText(for: reader.provenance)
        isPrepared = true
    }

    /// Recognizes the text of a frame with the time limit for each request, once the reader is ready.
    private func recognize(
        _ work: @escaping @Sendable (any TextReader, TimeLimit.Bound) async throws -> FrameText
    ) async throws(RecognitionFailure) -> FrameText {
        do {
            try await prepare()
            return try await work(reader, TimeLimit.Bound(duration: recognitionTimeLimit, clock: clock))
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
