import CoreVideo
import OSLog
import Synchronization

/// Recognizes the text of captured frames in the background and stores it in the library.
///
/// Recognition is the most expensive step of capture, so it runs at low priority, one frame
/// at a time. When frames arrive faster than they can be read, new ones are skipped and
/// stay without text.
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
        case drain(CheckedContinuation<Void, Never>)
    }

    /// Frames waiting beyond this are skipped rather than queued without bound.
    private static let maximumPendingJobCount = 3
    /// A frame whose text takes longer than this to read stays without text, so one
    /// pathological image cannot hold up the frames behind it.
    private static let maximumRecognitionDuration: Duration = .seconds(10)

    private let library: Library
    private let commands: AsyncStream<Command>.Continuation
    private let pendingJobCount = Atomic<Int>(0)
    private var recognizer = TextRecognizer()
    private var nextContentID: Int64
    /// The last content stored per display. Consecutive frames often show the same text
    /// (a moving pointer, a playing video), and then share one content row.
    private var latestContent: [CGDirectDisplayID: (id: Int64, content: FrameContent)] = [:]
    private let logger = Logger(subsystem: "Capture", category: "TextIndexer")

    init(library: Library, lastContentID: Int64) {
        self.library = library
        nextContentID = lastContentID + 1
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                switch command {
                case .index(let job):
                    await self?.index(job)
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
            guard let recognized = try await recognize(job.pixelBuffer), !recognized.lines.isEmpty else { return }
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
        }
    }

    /// Recognizes the text of a frame, or returns `nil` when that takes too long.
    private func recognize(_ pixelBuffer: CVReadOnlyPixelBuffer) async throws -> FrameContent? {
        let recognition = Task(priority: .utility) { [recognizer] in try await recognizer.recognize(pixelBuffer) }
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
