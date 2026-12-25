import CoreVideo
import OSLog

/// Recognizes the text of captured frames in the background and stores it in the library.
///
/// Recognition is the most expensive step of capture, so it runs at background priority, one
/// frame at a time, the newest first, and at utility priority only while it is late
/// (`FrameWorkQueue`). When frames arrive faster than they can be read, the older ones are let
/// go and stay without text for the time being: the library keeps them as not read, and they
/// are read from their chunk once it is sealed. A frame whose
/// reading failed or took too long is unfinished, and is read again after those. Frames read
/// later are read a chunk at a time (`ChunkFrames`), the chunk of the newest first. The frames of a
/// chunk that cannot be decoded now wait, until it is taken for one that cannot be read
/// (`ChunkDecodingFailures`).
actor TextIndexer {
    private struct Job: Sendable {
        let frameID: Int64
        let displayID: CGDirectDisplayID
        let pixelBuffer: CVReadOnlyPixelBuffer
        let frontWindow: CGRect?
    }

    /// Only this many captured frames are held in memory for reading; older ones are let go.
    private static let maximumPendingJobCount = 3
    /// A frame someone waits for, one of whose requests to read takes longer than this, is left
    /// unfinished, to be read again later, so that one pathological image cannot hold up the
    /// frames behind it. A request normally takes a tenth of a second. The limit is of
    /// one request, not of a frame: a frame is read in up to a dozen requests, and while other
    /// work keeps the Neural Engine busy each waits, so a limit on the whole frame failed
    /// frames whose every request was in time. The time Vision takes to get its models ready
    /// is not counted: the sample has its own limit.
    static let recognitionTimeLimit: Duration = .seconds(10)
    /// The same limit for a frame nobody waits for. At background priority a request shares the
    /// efficiency cores with the other background work of the Mac, such as Spotlight's, and can
    /// take half a minute and be right. Vision does not stop a request that is given up on, and
    /// nothing else can be read until it returns, so a shorter limit would save no time and lose
    /// the text. This one is for a request that never returns.
    static let backgroundTimeLimit: Duration = .seconds(120)

    private let library: Library
    private let queue: FrameWorkQueue<Job>
    /// The two Vision APIs work independently. A long-running request on the serial
    /// reader must not hold off the parallel reader when someone opens search.
    private let preparationLimit: TimeLimit.Bound
    private let limit: TimeLimit.Bound
    private var busy: Bool {
        limit.hasWorkInFlight(inParallel: TextRecognizer.Order(Task.currentPriority) == .atOnce)
    }

    private let reader: any TextReader
    /// A service error calls for a new sample. Neither that nor a library error calls
    /// for repeating the other part of preparation.
    private var readerPrepared = false
    private var libraryPrepared = false
    /// The last reading stored per display. Consecutive frames often show the same text
    /// (a moving pointer, a playing video), and then share one reading.
    private var latestContent: [CGDirectDisplayID: FrameContent] = [:]
    /// What was read of the last captured frame of each display, from which the next is read:
    /// only what changed since is read again.
    private var latestReading: [CGDirectDisplayID: FrameText] = [:]
    private static let signposter = OSSignposter(subsystem: "Capture", category: .pointsOfInterest)
    private let logger = Logger(subsystem: "Capture", category: "TextIndexer")

    /// - Parameter reader: What reads the text: Vision's `TextRecognizer` in the app.
    init(
        library: Library, recognitionTimeLimit: Duration = TextIndexer.recognitionTimeLimit,
        backgroundTimeLimit: Duration = TextIndexer.backgroundTimeLimit,
        clock: any Clock<Duration>, reader: any TextReader
    ) {
        self.library = library
        self.reader = reader
        // Compiling the models can itself take a minute. Allow twice that for the sample.
        preparationLimit = TimeLimit.Bound(duration: .seconds(120), clock: clock)
        limit = TimeLimit.Bound(duration: recognitionTimeLimit, backgroundDuration: backgroundTimeLimit, clock: clock)
        queue = FrameWorkQueue(maximumCapturedCount: Self.maximumPendingJobCount, clock: clock)
        queue.start(
            captured: { [weak self] job in _ = await self?.index(job) },
            waiting: { [weak self] limit, batch, shouldStop in
                await self?.readWaitingFrames(limit: limit, batch: batch, shouldStop: shouldStop) ?? .finished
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

    /// Has the frames captured since `date` that were let go read, now that a chunk that holds
    /// them is sealed. Returns at once.
    nonisolated func chunkWasSealed(startingAt date: Date) {
        queue.beginWaitingFrames(since: date)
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

    /// A service error calls for a new preparation. A timeout ends the run
    /// even if Vision returns before the capture's state reaches the library.
    private enum CaptureFailure: Error {
        case service
        case stop
    }

    private func index(_ job: Job) async -> CaptureFailure? {
        do {
            guard await prepare() else { return .stop }
            let reading: FrameText
            switch try await recognize(
                job.pixelBuffer, frameID: job.frameID, after: latestReading[job.displayID], source: .captured
            ) {
            case .read(let frame): reading = frame
            case .skip: return .service
            case .stop, .retryBatch: return .stop
            }
            latestReading[job.displayID] = reading
            let recognized = reading.content
            guard !recognized.lines.isEmpty else {
                try await library.setNoText(forFrame: job.frameID)
                return nil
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
            return nil
        } catch {
            logger.error("Could not store the text of a captured frame: \(error.localizedDescription)")
            return .stop
        }
    }

    private func readWaitingFrames(limit: Int, batch: FrameWorkQueue<Job>.Batch, shouldStop: @Sendable () -> Bool) async -> FrameWorkQueue<Job>.BatchOutcome {
        // The reader is made ready first: that is when frames read by another reader start to wait.
        guard await prepare() else { return .failed }
        let outcome: FrameWorkQueue<Job>.BatchOutcome
        do {
            outcome = try await readBatch(limit: limit, batch: batch, shouldStop: shouldStop)
        } catch {
            // A failed state write leaves the same frame waiting. Do not select it again in this run.
            logger.error("Could not read or store the text state of stored frames: \(error.localizedDescription)")
            outcome = .failed
        }
        // The text that frames read again showed before goes once for the batch.
        do {
            try await library.deleteReplacedText()
        } catch {
            // A failed commit restores waiting frames. Do not select them again in this run.
            logger.error("Could not commit replacement text: \(String(describing: error))")
            return .failed
        }
        return outcome
    }

    /// Notes that a chunk could not be decoded, and gives up `frameIDs` when it is taken for one that cannot be read.
    /// - Returns: Whether it was given up; otherwise its frames wait for a later pass.
    private func giveUp(_ chunk: String, after error: any Error, frames frameIDs: [Int64]) async throws -> Bool {
        let lastSaved = await library.lastSaved
        guard library.chunkDecoding.withLock({ $0.failed(chunk, error, at: .now, lastSaved: lastSaved, pause: library.retryInterval) }) else {
            logger.error("Could not decode a stored chunk, whose frames' text is read again later: \(error.localizedDescription)")
            return false
        }
        logger.error("Could not decode a stored chunk, whose frames' text is given up on: \(error.localizedDescription)")
        if !frameIDs.isEmpty { try await library.setTextState(.unreadable, forFrames: frameIDs, readFrom: chunk) }
        return true
    }

    private struct Interrupted: Sendable {
        let next: FrameReference
        let reading: FrameText
        let remaining: Int
        let lastIndex: Int
    }

    /// Reads the frames of one chunk that wait in the library.
    private func readBatch(limit: Int, batch: FrameWorkQueue<Job>.Batch, shouldStop: @Sendable () -> Bool) async throws -> FrameWorkQueue<Job>.BatchOutcome {
        let selected = try await library.framesAwaitingText(limit: limit, since: batch.since, skipping: batch.skipped)
        guard let first = selected.first?.frame else { return .finished }
        let chunk = first.chunkRelativePath
        var waiting = selected[...]
        var earlier: FrameText?
        // Deleting or rewriting a movie changes the path, even for frames
        // that keep the same id and index. Check the fresh selection first.
        if let saved = batch.takeSaved() as? Interrupted, saved.next == first {
            earlier = saved.reading
            // Keep the original batch boundary. Otherwise each interruption
            // extends how long small changes can escape pairwise comparison.
            waiting = waiting.prefix(saved.remaining).prefix { $0.frame.chunkIndex <= saved.lastIndex }
        }
        let items = Dictionary(uniqueKeysWithValues: waiting.map { ($0.frame.chunkIndex, $0) })
        if library.chunkDecoding.withLock({ $0.isPaused(chunk, at: .now) }) { return .skipped(waiting.map(\.frame.id)) }
        let frames: ChunkFrames
        do {
            frames = try await ChunkFrames(waiting.map(\.frame.chunkIndex), ofChunkAt: library.location.chunkURL(relativePath: chunk))
        } catch {
            if Task.isCancelled { return .continuing }
            guard try await giveUp(chunk, after: error, frames: waiting.map(\.frame.id)) else { return .skipped(waiting.map(\.frame.id)) }
            return .continuing
        }
        // The frames of a chunk are of one display, in the order they were captured.
        var following: Int?
        while !shouldStop() {
            let next: (index: Int, pixelBuffer: CVReadOnlyPixelBuffer)?
            do {
                next = try await frames.next()
                if next == nil { library.chunkDecoding.withLock { $0.succeeded(chunk, decoded: frames.isDecoded, at: .now) } }
            } catch {
                if Task.isCancelled { return .continuing }
                // Given up, the frames not decoded yet are unreadable with those the file does not hold.
                guard try await giveUp(chunk, after: error, frames: []) else {
                    return .skipped(frames.missing.compactMap { items[$0]?.frame.id })
                }
                next = nil
            }
            guard let next, let item = items[next.index] else {
                // The file holds no more of the frames: they cannot be read.
                try await library.setTextState(.unreadable, forFrames: frames.missing.compactMap { items[$0]?.frame.id }, readFrom: chunk)
                return .continuing
            }
            // The decoder can pass over a missing frame, and the movie can
            // change while it opens. Check the handoff only on resumption.
            if following == nil, next.index != first.chunkIndex { earlier = nil }
            let resumed = following == nil && earlier != nil
            if resumed, try await library.frame(id: first.id) != first { return .continuing }
            let reading: FrameText
            switch try await recognize(next.pixelBuffer, frameID: item.frame.id, after: earlier, source: resumed ? .resumed : .stored) {
            case .read(let frame): reading = frame
            case .skip: return .skipped([item.frame.id])
            case .retryBatch: return .continuing
            case .stop: return .failed
            }
            earlier = reading
            following = next.index + 1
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
        }
        if let following, let earlier, let last = waiting.last,
           let next = waiting.firstIndex(where: { $0.frame.chunkIndex == following }) {
            return .interrupted(Interrupted(
                next: waiting[next].frame, reading: earlier,
                remaining: waiting[next...].count, lastIndex: last.frame.chunkIndex
            ))
        }
        return .continuing
    }

    /// The sample gives the system time to load its models before timed requests begin.
    /// A failed preparation has not tried a frame, so it changes no frame's state.
    private func prepare() async -> Bool {
        guard !Task.isCancelled, !busy else { return false }
        if !readerPrepared {
            guard !preparationLimit.hasWorkInFlight(), !limit.hasWorkInFlight() else { return false }
            do {
                try await preparationLimit.run { [reader] in try await reader.prepare() }
                readerPrepared = true
            } catch {
                if !Task.isCancelled { readerFailed(error, preparing: true) }
                return false
            }
        }
        guard !libraryPrepared else { return true }
        do {
            try await library.prepareText(for: reader.provenance)
            libraryPrepared = true
            return true
        } catch {
            logger.error("Could not prepare the library for reading text: \(error.localizedDescription)")
            return false
        }
    }

    private enum Attempt {
        case read(FrameText)
        case skip
        case retryBatch
        case stop
    }

    private enum Source { case captured, stored, resumed }

    /// The stored reader is between requests. Use its task to service a new
    /// image without preempting an active request or losing completed tiles.
    private nonisolated func checkpoint() async throws {
        guard let job = queue.takeCaptureBetweenRequests() else { return }
        let interval = Self.signposter.beginInterval("Yield to captured frame")
        defer { Self.signposter.endInterval("Yield to captured frame", interval) }
        // A failed live request owns its own retry and error. Leave the
        // interrupted frame waiting without charging it for that failure.
        if let failure = await index(job) { throw failure }
    }

    /// A timeout can be specific to one costly image. A service error, including a request
    /// cancelled by the service itself, calls for another warm-up on the next attempt.
    private func recognize(
        _ buffer: CVReadOnlyPixelBuffer, frameID: Int64, after earlier: FrameText?, source: Source
    ) async throws -> Attempt {
        guard !Task.isCancelled, !busy else { return .stop }
        do {
            let noise: UInt8 = source == .captured ? 0 : ChunkFrames.decodingNoise
            let name: StaticString = switch source {
            case .captured: "Read captured frame"
            case .resumed: "Read resumed stored frame"
            case .stored: earlier == nil ? "Read first stored frame" : "Read stored frame"
            }
            let reading: FrameText
            do {
                let interval = Self.signposter.beginInterval(name)
                defer { Self.signposter.endInterval(name, interval) }
                let yieldPoint: TextReader.Checkpoint?
                if source == .captured {
                    yieldPoint = nil
                } else {
                    yieldPoint = { try await self.checkpoint() }
                }
                reading = try await reader.read(buffer, after: earlier, noise: noise, limit: limit, checkpoint: yieldPoint)
            }
            guard !Task.isCancelled else { return .stop }
            if reading.usedModel { queue.modelSucceeded() }
            return .read(reading)
        } catch {
            guard !Task.isCancelled else { return .stop }
            // Preparation after a service error starts fresh, without a
            // saved reading. The queue checks for a retry delay first.
            if let failure = error as? CaptureFailure {
                return failure == .service && !busy ? .retryBatch : .stop
            }
            let outcome: Attempt
            if error is TimeLimit.Exceeded {
                // Stop this run even if the request ends just after the deadline. The
                // frames that wait could otherwise each take as long.
                logger.notice("A text request timed out. Further frames for that reader wait until the request returns.")
                outcome = .stop
            } else if error is TextRecognizer.PictureFailed {
                logger.error("Could not make a picture of the regions to read")
                outcome = .stop
            } else if error is CancellationError {
                // The reader's request was cancelled while this task was not: no fault of the
                // frame or the reader. As after a failure, the reader is made ready again first.
                logger.notice("A text request was cancelled. The reader is made ready again before the next frame.")
                readerPrepared = false
                queue.modelFailed()
                outcome = .skip
            } else {
                readerFailed(error, preparing: false)
                outcome = .skip
            }
            try await library.setTextState(.unfinished, forFrame: frameID)
            return outcome
        }
    }

    private func readerFailed(_ error: any Error, preparing: Bool) {
        readerPrepared = false
        queue.modelFailed()
        let failure = error as NSError
        let stage = preparing ? "prepare" : "read a frame"
        logger.error("Text reader could not \(stage, privacy: .public): \(failure.domain, privacy: .public) \(failure.code, privacy: .public) \(failure.localizedDescription)")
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
