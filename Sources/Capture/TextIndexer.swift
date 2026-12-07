import CoreVideo
import OSLog
import Synchronization

/// Recognizes the text of captured frames in the background and stores it in the library.
///
/// Recognition is the most expensive step of capture, so it runs at low priority, one frame
/// at a time. When frames arrive faster than they can be read, new ones are skipped and
/// stay without text for the time being: the library keeps them as not read, and they are
/// read later from their chunks, a few at a time, while nothing new is waiting.
actor TextIndexer {
    private struct Job: Sendable {
        let frameID: Int64
        let displayID: CGDirectDisplayID
        let pixelBuffer: CVReadOnlyPixelBuffer
        let frontWindow: CGRect?
        let title: String?
    }

    private enum Command: Sendable {
        case index(Job)
        case readWaitingFrames(limit: Int)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// Frames waiting beyond this are skipped rather than queued without bound.
    private static let maximumPendingJobCount = 3
    /// A frame whose text takes longer than this to read stays without text, so one
    /// pathological image cannot hold up the frames behind it.
    private static let maximumRecognitionDuration: Duration = .seconds(10)

    private let library: Library
    /// Decodes stored frames, for reading the ones that were passed over.
    private let imageProvider: FrameImageProvider?
    private let commands: AsyncStream<Command>.Continuation
    private let pendingJobCount = Atomic<Int>(0)
    private var recognizer = TextRecognizer()
    private var nextContentID: Int64
    /// The last content stored per display. Consecutive frames often show the same text
    /// (a moving pointer, a playing video), and then share one content row.
    private var latestContent: [CGDirectDisplayID: (id: Int64, content: FrameContent)] = [:]
    private let logger = Logger(subsystem: "Capture", category: "TextIndexer")

    init(library: Library, lastContentID: Int64, imageProvider: FrameImageProvider? = nil) {
        self.library = library
        self.imageProvider = imageProvider
        nextContentID = lastContentID + 1
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                switch command {
                case .index(let job):
                    await self?.index(job)
                case .readWaitingFrames(let limit):
                    await self?.readWaitingFrames(limit: limit)
                case .drain(let continuation):
                    continuation.resume()
                }
            }
        }
    }

    /// - Parameters:
    ///   - frontWindow: The frontmost window as a unit rectangle of the frame, top-left
    ///     origin. Text inside it counts for more in search than text behind it.
    ///   - title: The frontmost window's title, searchable along with the text.
    nonisolated func enqueue(
        frameID: Int64, displayID: CGDirectDisplayID, pixelBuffer: CVReadOnlyPixelBuffer,
        frontWindow: CGRect? = nil, title: String? = nil
    ) {
        guard pendingJobCount.load(ordering: .relaxed) < Self.maximumPendingJobCount else { return }
        pendingJobCount.add(1, ordering: .relaxed)
        commands.yield(.index(Job(
            frameID: frameID, displayID: displayID, pixelBuffer: pixelBuffer, frontWindow: frontWindow, title: title
        )))
    }

    /// Reads up to `limit` stored frames that nobody has read yet, newest first. It stops
    /// as soon as a newly captured frame waits: those come first.
    nonisolated func readWaitingFrames(limit: Int) {
        commands.yield(.readWaitingFrames(limit: limit))
    }

    /// Returns once every frame enqueued so far has been recognized and stored.
    nonisolated func drain() async {
        await withCheckedContinuation { commands.yield(.drain($0)) }
    }

    func setUsesAdditionalLanguages(_ usesAdditionalLanguages: Bool) {
        recognizer.usesAdditionalLanguages = usesAdditionalLanguages
    }

    private func index(_ job: Job) async {
        defer { pendingJobCount.subtract(1, ordering: .relaxed) }
        do {
            guard let recognized = try await recognize({ try await $0.recognize(job.pixelBuffer) }) else {
                try await library.setTextState(.unreadable, forFrame: job.frameID)
                return
            }
            guard !recognized.lines.isEmpty else {
                try await library.setTextState(.read, forFrame: job.frameID)
                return
            }
            let content = recognized.partitioned(byFrontWindow: job.frontWindow)
            if let latest = latestContent[job.displayID], latest.content.isSameScreen(as: content) {
                try await library.setContent(id: latest.id, forFrame: job.frameID)
            } else {
                let id = nextContentID
                nextContentID += 1
                latestContent[job.displayID] = (id, content)
                try await library.setContent(id: id, inserting: (content, job.title), forFrame: job.frameID)
            }
        } catch {
            logger.error("Text recognition failed: \(error.localizedDescription)")
            try? await library.setTextState(.unreadable, forFrame: job.frameID)
        }
    }

    private func readWaitingFrames(limit: Int) async {
        guard let imageProvider, let waiting = try? await library.framesAwaitingText(limit: limit) else { return }
        for item in waiting {
            guard pendingJobCount.load(ordering: .relaxed) == 0 else { return }
            do {
                let image = try await imageProvider.image(for: item.frame)
                guard let recognized = try await recognize({ try await $0.recognize(image) }) else {
                    try await library.setTextState(.unreadable, forFrame: item.frame.id)
                    continue
                }
                guard !recognized.lines.isEmpty else {
                    try await library.setTextState(.read, forFrame: item.frame.id)
                    continue
                }
                // Where the window lay on the display is known only if the display is
                // still there; without it no line counts as the front window's.
                let display = CGDisplayBounds(item.displayID)
                let window = item.windowFrame.flatMap { display.isEmpty ? nil : CapturePipeline.unitRect(of: $0, in: display) }
                let id = nextContentID
                nextContentID += 1
                try await library.setContent(
                    id: id, inserting: (recognized.partitioned(byFrontWindow: window), item.frame.windowTitle), forFrame: item.frame.id
                )
            } catch {
                logger.error("Could not read a stored frame: \(error.localizedDescription)")
                try? await library.setTextState(.unreadable, forFrame: item.frame.id)
            }
        }
    }

    /// Recognizes the text of a frame, or returns `nil` when that takes too long.
    private func recognize(
        _ work: @escaping @Sendable (TextRecognizer) async throws -> FrameContent
    ) async throws -> FrameContent? {
        let recognition = Task(priority: .utility) { [recognizer] in try await work(recognizer) }
        let timeLimit = Task {
            try await Task.sleep(for: Self.maximumRecognitionDuration)
            recognition.cancel()
        }
        defer { timeLimit.cancel() }
        do {
            return try await recognition.value
        } catch where recognition.isCancelled {
            logger.notice("Text recognition exceeded its time limit; the frame stays without text")
            return nil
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
