import CoreVideo
import OSLog
import Synchronization

/// Turns captured samples into library records: encodes each frame into its display's
/// current chunk, tracks which app segment it belongs to, and hands it to the text indexer.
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
    /// A segment ends when nothing was recorded for this long, even if the same window is
    /// still in front afterwards. `TimelineLayout` merges by it too.
    static let segmentContinuationInterval: TimeInterval = 240
    /// Samples waiting beyond this are dropped rather than queued without bound.
    private static let maximumPendingSampleCount = 4

    private let library: Library
    private let indexer: TextIndexer
    private let currentActivity: @Sendable () -> ActivitySnapshot
    private let commands: AsyncStream<Command>.Continuation
    private let pendingSampleCount = Atomic<Int>(0)
    private let logger = Logger(subsystem: "Capture", category: "CapturePipeline")

    private var nextChunkID: Int64
    private var nextSegmentID: Int64
    private var nextFrameID: Int64
    private var openChunks: [CGDirectDisplayID: OpenChunk] = [:]
    private var currentSegment: (id: Int64, context: ActivityContext, endDate: Date)?

    /// - Parameter currentActivity: Reports what is frontmost when a sample arrives.
    init(
        library: Library, indexer: TextIndexer, seeds: IdentifierSeeds,
        currentActivity: @escaping @Sendable () -> ActivitySnapshot
    ) {
        self.library = library
        self.indexer = indexer
        self.currentActivity = currentActivity
        nextChunkID = seeds.chunk + 1
        nextSegmentID = seeds.segment + 1
        nextFrameID = seeds.frame + 1
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                await self?.perform(command)
            }
        }
    }

    /// Accepts a captured sample. Callable from any thread; never blocks.
    nonisolated func submit(_ sample: CaptureSample) {
        guard pendingSampleCount.load(ordering: .relaxed) < Self.maximumPendingSampleCount else { return }
        pendingSampleCount.add(1, ordering: .relaxed)
        commands.yield(.sample(sample))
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
            } catch {
                logger.error("Failed to record frame: \(error.localizedDescription)")
            }
        case .seal(let continuation):
            for displayID in Array(openChunks.keys) {
                await sealChunk(of: displayID)
            }
            currentSegment = nil
            continuation.resume()
        }
    }

    private func record(_ sample: CaptureSample) async throws {
        let activity = currentActivity()
        let segmentID = try await segmentID(for: activity.context, at: sample.date)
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
            id: nextFrameID, date: sample.date, chunkID: chunk.record.id, chunkIndex: index, segmentID: segmentID
        )
        nextFrameID += 1
        try await library.insert(frame, extendingSegmentTo: sample.date)
        indexer.enqueue(
            frameID: frame.id, displayID: sample.displayID, pixelBuffer: sample.pixelBuffer,
            frontWindow: activity.windowFrame.map { Self.unitRect(of: $0, in: CGDisplayBounds(sample.displayID)) },
            title: activity.context.windowTitle
        )
    }

    /// A rectangle in global display coordinates as a unit rectangle of one display.
    private static func unitRect(of rect: CGRect, in display: CGRect) -> CGRect {
        guard display.width > 0, display.height > 0 else { return .null }
        return CGRect(
            x: (rect.minX - display.minX) / display.width, y: (rect.minY - display.minY) / display.height,
            width: rect.width / display.width, height: rect.height / display.height
        )
    }

    /// Returns the segment for `context`, starting a new one when the frontmost window
    /// changed or recording resumes after a pause.
    private func segmentID(for context: ActivityContext, at date: Date) async throws -> Int64 {
        if let segment = currentSegment, segment.context == context,
           date < segment.endDate.addingTimeInterval(Self.segmentContinuationInterval) {
            currentSegment?.endDate = date
            return segment.id
        }
        let segment = SegmentRecord(
            id: nextSegmentID, bundleID: context.bundleID, appName: context.appName, windowTitle: context.windowTitle,
            url: context.url, displayID: context.displayID, startDate: date, endDate: date
        )
        nextSegmentID += 1
        try await library.insert(segment)
        currentSegment = (segment.id, context, date)
        return segment.id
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
            displayID: sample.displayID, width: width, height: height, startDate: sample.date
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
