import CoreVideo
import OSLog
import Synchronization

/// Turns captured samples into library records: encodes each frame into its display's
/// current chunk, notes which window was in front, and hands it to the text indexer.
///
/// All work arrives through one ordered command stream, so commands never interleave and
/// library rows are always written in a consistent order.
actor CapturePipeline {
    private enum Command: Sendable {
        case sample(CaptureSample)
        case seal(CheckedContinuation<Void, Never>)
    }

    private struct OpenChunk {
        let record: ChunkRecord
        let writer: ChunkWriter
    }

    /// A chunk is sealed once it holds this many frames or has been open this long.
    private static let maximumChunkFrameCount = 150
    private static let maximumChunkDuration: TimeInterval = 300
    /// Samples waiting beyond this are dropped rather than queued without bound.
    private static let maximumPendingSampleCount = 4

    private let library: Library
    private let indexer: TextIndexer
    /// Absent while the picture models are not installed.
    private var pictureIndexer: PictureIndexer?
    private let frontWindow: @Sendable (Date) async -> FrontWindow?
    private let commands: AsyncStream<Command>.Continuation
    private let pendingSampleCount = Atomic<Int>(0)
    private let logger = Logger(subsystem: "Capture", category: "CapturePipeline")
    /// Called when frames stop being stored (`false`) and when they are stored again (`true`).
    private let storageObserver = Mutex<(@Sendable (Bool) -> Void)?>(nil)
    private var isStoring = true

    private var nextChunkID: Int64
    private var nextFrameID: Int64
    private var openChunks: [CGDirectDisplayID: OpenChunk] = [:]

    /// - Parameter frontWindow: Reports the window in front at the time a sample was taken.
    init(
        library: Library, indexer: TextIndexer, seeds: IdentifierSeeds,
        frontWindow: @escaping @Sendable (Date) async -> FrontWindow?
    ) {
        self.library = library
        self.indexer = indexer
        self.frontWindow = frontWindow
        nextChunkID = seeds.chunk + 1
        nextFrameID = seeds.frame + 1
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                await self?.perform(command)
            }
        }
    }

    /// Sets who is told when frames stop being stored (`false`) and when they are stored
    /// again (`true`).
    nonisolated func observeStorage(_ observer: @escaping @Sendable (Bool) -> Void) {
        storageObserver.withLock { $0 = observer }
    }

    /// Accepts a captured sample. Callable from any thread; never blocks.
    nonisolated func submit(_ sample: CaptureSample) {
        guard pendingSampleCount.load(ordering: .relaxed) < Self.maximumPendingSampleCount else { return }
        pendingSampleCount.add(1, ordering: .relaxed)
        commands.yield(.sample(sample))
    }

    /// Has the pictures of the frames to come found by `indexer`, or by nobody.
    func setPictureIndexer(_ indexer: PictureIndexer?) {
        pictureIndexer = indexer
    }

    /// Finishes every open chunk, making all frames captured so far readable from disk.
    nonisolated func seal() async {
        await withCheckedContinuation { commands.yield(.seal($0)) }
    }

    private func perform(_ command: Command) async {
        switch command {
        case .sample(let sample):
            pendingSampleCount.subtract(1, ordering: .relaxed)
            do {
                try await record(sample)
                if !isStoring {
                    isStoring = true
                    storageObserver.withLock { $0 }?(true)
                }
            } catch {
                logger.error("Failed to record frame: \(error.localizedDescription)")
                if isStoring {
                    isStoring = false
                    storageObserver.withLock { $0 }?(false)
                }
            }
        case .seal(let continuation):
            for displayID in Array(openChunks.keys) {
                await sealChunk(of: displayID)
            }
            continuation.resume()
        }
    }

    private func record(_ sample: CaptureSample) async throws {
        let window = await frontWindow(sample.date)
        let chunk = try await chunk(for: sample)
        let index: Int
        do {
            index = try await chunk.writer.append(sample.pixelBuffer)
        } catch {
            // A writer that failed once stays failed; start a fresh chunk with the next frame.
            await sealChunk(of: sample.displayID)
            throw error
        }
        let frame = FrameRecord(
            id: nextFrameID, date: sample.date, chunkID: chunk.record.id, chunkIndex: index, windowSpanID: window?.spanID
        )
        nextFrameID += 1
        try await library.insert(frame)
        indexer.enqueue(
            frameID: frame.id, displayID: sample.displayID, pixelBuffer: sample.pixelBuffer,
            frontWindow: window?.frame.map { Self.unitRect(of: $0, in: CGDisplayBounds(sample.displayID)) }
        )
        pictureIndexer?.enqueue(frameID: frame.id, pixelBuffer: sample.pixelBuffer)
    }

    /// A rectangle in global display coordinates as a unit rectangle of one display.
    static func unitRect(of rect: CGRect, in display: CGRect) -> CGRect {
        guard display.width > 0, display.height > 0 else { return .null }
        return CGRect(
            x: (rect.minX - display.minX) / display.width, y: (rect.minY - display.minY) / display.height,
            width: rect.width / display.width, height: rect.height / display.height
        )
    }

    /// Returns the open chunk for the sample's display, sealing the previous one when it is
    /// full, too old, or no longer matches the display's size.
    private func chunk(for sample: CaptureSample) async throws -> OpenChunk {
        let (width, height) = sample.pixelBuffer.withUnsafeBuffer { (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) }
        if let open = openChunks[sample.displayID] {
            let isReusable = open.writer.width == width && open.writer.height == height
                && open.writer.frameCount < Self.maximumChunkFrameCount
                && sample.date.timeIntervalSince(open.record.startDate) < Self.maximumChunkDuration
            if isReusable { return open }
            await sealChunk(of: sample.displayID)
        }
        let id = nextChunkID
        nextChunkID += 1
        let record = ChunkRecord(
            id: id, relativePath: library.location.chunkRelativePath(id: id, startDate: sample.date),
            displayID: sample.displayID, width: width, height: height, startDate: sample.date, scale: sample.scale
        )
        let writer = try ChunkWriter(
            url: library.location.chunkURL(relativePath: record.relativePath), width: width, height: height
        )
        try await library.insert(record)
        let open = OpenChunk(record: record, writer: writer)
        openChunks[sample.displayID] = open
        return open
    }

    private func sealChunk(of displayID: CGDirectDisplayID) async {
        guard let open = openChunks.removeValue(forKey: displayID) else { return }
        let byteCount = await open.writer.finish()
        do {
            try await library.sealChunk(id: open.record.id, frameCount: open.writer.frameCount, byteCount: byteCount)
        } catch {
            logger.error("Failed to seal chunk \(open.record.id): \(error.localizedDescription)")
        }
    }
}
