import CoreVideo
import OSLog
import Synchronization

/// Turns captured samples into library records: encodes each frame into its display's
/// current chunk, notes which window was in front, and hands it to the text indexer; a sealed
/// chunk goes to the picture indexer.
///
/// Samples and seals are done one after another in the order they came (`OrderedTasks`), so
/// they never interleave and library rows are always written in a consistent order. A seal
/// that someone waits for raises the samples before it, so opening the overlay does not wait
/// on utility-priority work while the Mac is busy.
actor CapturePipeline {
    private struct OpenChunk {
        let record: ChunkRecord
        let writer: ChunkWriter
        let deadline: Duration
    }

    /// A chunk is sealed once it holds this many frames or has been open this long.
    private static let maximumChunkFrameCount = 150
    static let maximumChunkDuration: TimeInterval = 300
    /// Samples waiting beyond this are dropped rather than queued without bound.
    private static let maximumPendingSampleCount = 4

    /// Chunk age does not run backward if the system date changes.
    private nonisolated let elapsed: @Sendable () -> Duration
    private let library: Library
    private let indexer: TextIndexer
    /// Absent while the picture models are not installed.
    private var pictureIndexer: PictureIndexer?
    private let encoders: VideoEncoders
    private let storeFrame: ChunkWriter.Store
    private let chunkWasSealed: @Sendable (Date) -> Void
    private let frontWindow: @Sendable (Date, CGDirectDisplayID) -> Task<FrontWindow.Observation, Never>
    private let work: OrderedTasks
    /// A sample counts as unreadable as soon as it is submitted, including a late sample
    /// taken before a recent seal. A scroll to any earlier moment can skip the queue.
    private struct Pending {
        var count = 0
        var earliest = Date.distantFuture
        var nextDeadline: Duration?
        /// The writers of the open chunks.
        var writers: [ChunkWriter.Watch] = []
        var overdueSeal: Task<Void, Never>?
    }
    private let pending = Mutex(Pending())
    nonisolated var unreadableFrom: Date {
        min(pending.withLock { $0.earliest }, library.waitingChunks.withLock { $0.earliest })
    }
    private let logger = Logger(subsystem: "Capture", category: "CapturePipeline")
    /// Whether frames are stored, and why not.
    nonisolated enum Storage: Equatable, Sendable {
        case storing
        /// A frame could not be stored, for the reason its error says, if it says one, and none
        /// captured since is known to be saved, or a finished chunk cannot be sealed.
        case notStoring(StorageFailure?)
    }

    private let frames: FrameStorage
    nonisolated var storage: Storage { frames.state }

    private var nextChunkID: Int64
    private var nextFrameID: Int64
    private var openChunks: [CGDirectDisplayID: OpenChunk] = [:]

    /// - Parameters:
    ///   - encoders: Encode the movies; a test gives ones that do not answer.
    ///   - storeFrame: Stores an encoded frame in its movie; a test gives one that fails.
    ///   - chunkWasSealed: Told the date a chunk starts at once it is sealed: the text indexer
    ///     then reads the frames of it that it let go.
    ///   - frontWindow: Reports the window in front on a display at the time a sample was taken.
    init(
        library: Library, indexer: TextIndexer, seeds: IdentifierSeeds, clock: some Clock<Duration>,
        work: OrderedTasks = OrderedTasks(priority: .utility), encoders: VideoEncoders = .shared, storeFrame: @escaping ChunkWriter.Store = { try await $0.append($1) },
        chunkWasSealed: @escaping @Sendable (Date) -> Void = { _ in },
        frontWindow: @escaping @Sendable (Date, CGDirectDisplayID) -> Task<FrontWindow.Observation, Never>
    ) {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        self.library = library
        frames = FrameStorage(library: library)
        self.indexer = indexer
        self.work = work
        self.encoders = encoders
        self.storeFrame = storeFrame
        self.chunkWasSealed = chunkWasSealed
        self.frontWindow = frontWindow
        nextChunkID = seeds.chunk + 1
        nextFrameID = seeds.frame + 1
    }

    /// Sets who is told that `storage` changed.
    nonisolated func observeStorage(_ observer: @escaping @Sendable () -> Void) {
        frames.observe(observer)
    }

    /// Accepts a captured sample. Callable from any thread; never blocks.
    nonisolated func submit(_ sample: CaptureSample) {
        let accepted = pending.withLock { pending in
            guard pending.count < Self.maximumPendingSampleCount else { return false }
            pending.count += 1
            pending.earliest = min(pending.earliest, sample.date)
            return true
        }
        guard accepted else {
            sample.outcome.fail()
            return
        }
        let captured = elapsed()
        let moment = frames.captured(sample)
        let observation = frontWindow(sample.date, sample.displayID)
        work.add { await self.store(sample, at: captured, moment: moment, observation: observation) }
    }

    /// Has the pictures of each chunk found by `indexer` once it is sealed, or by nobody.
    func setPictureIndexer(_ indexer: PictureIndexer?) {
        pictureIndexer = indexer
    }

    /// Finishes the open chunks holding frames through the requested date, all by default.
    /// The samples submitted before it are stored first, at the priority of the caller.
    nonisolated func seal(through date: Date = .distantFuture) async {
        guard date >= unreadableFrom else { return }
        await work.add { await self.sealOpenChunks(through: date) }.value
    }

    /// A display can stop changing before the last frame has been read, and an image can be
    /// lost after its row was stored, when no later image comes to find that out. Check the age
    /// and the writers on turns the recorder already takes, without waiting on a writer or
    /// queuing another seal while it is busy. A background read can wait for the same seal.
    @discardableResult
    nonisolated func sealOverdue() -> Task<Void, Never>? {
        pending.withLock { pending in
            guard pending.nextDeadline.map({ elapsed() >= $0 }) ?? false || pending.writers.contains(where: \.hasFailed)
                || library.waitingChunks.withLock({ $0.canBeTried })
            else { return nil }
            if let seal = pending.overdueSeal { return seal }
            // OrderedTasks only submits work under its lock. The work itself, including
            // clearing this task, takes the pending lock after submission.
            let seal = work.add { await self.sealOverdueChunks() }
            pending.overdueSeal = seal
            return seal
        }
    }

    private func sealOverdueChunks() async {
        // A second display can reach its deadline, or fail, while the first writer finishes.
        while let due = openChunks.first(where: { $0.value.deadline <= elapsed() || $0.value.writer.watch.hasFailed }) {
            await sealChunk(of: due.key)
        }
        await sealFinishedChunks()
        updateUnreadableFrom()
        pending.withLock { $0.overdueSeal = nil }
    }

    private func store(_ sample: CaptureSample, at captured: Duration, moment: Int, observation: Task<FrontWindow.Observation, Never>) async {
        pending.withLock { $0.count -= 1 }
        defer { updateUnreadableFrom() }
        do {
            switch await observation.value {
            case .observed(let window): try await record(sample, at: captured, moment: moment, window: window)
            case .invalidated: sample.outcome.fail()
            case .notStored(let error): throw error
            }
        } catch {
            logger.error("Failed to record frame: \(error.localizedDescription)")
            frames.lost(error)
        }
    }

    /// Finishes the open chunks of the displays that are not among `displayIDs`. A display
    /// that went away gives no more frames, so nothing else would finish its chunk until
    /// capture stops. The samples submitted before it are stored first.
    nonisolated func sealChunks(except displayIDs: Set<CGDirectDisplayID>) async {
        await work.add { await self.sealOpenChunks(except: displayIDs) }.value
    }

    private func sealOpenChunks(through date: Date = .distantFuture, except kept: Set<CGDirectDisplayID> = []) async {
        for (displayID, chunk) in openChunks where !kept.contains(displayID) && chunk.record.startDate <= date {
            await sealChunk(of: displayID)
        }
        await sealFinishedChunks()
        updateUnreadableFrom()
    }

    /// Only this ordered work can change the open chunks. A sample submitted during
    /// that work can move the boundary back. Leave it there until the last one is stored.
    private func updateUnreadableFrom() {
        let earliest = openChunks.values.map(\.record.startDate).min() ?? .distantFuture
        let deadline = openChunks.values.map(\.deadline).min()
        let writers = openChunks.values.map(\.writer.watch)
        pending.withLock {
            if $0.count == 0 { $0.earliest = earliest }
            $0.nextDeadline = deadline
            $0.writers = writers
        }
    }

    private func record(_ sample: CaptureSample, at captured: Duration, moment: Int, window: FrontWindow?) async throws {
        let observed = try await window?.afterRollbackIfNeeded()
        let chunk = try await chunk(for: sample, at: captured)
        let index: Int
        do {
            index = try await chunk.writer.append(sample.pixelBuffer)
        } catch {
            // A writer that failed once stays failed; start a fresh chunk with the next frame.
            await sealChunk(of: sample.displayID)
            throw error
        }
        let id = nextFrameID
        nextFrameID += 1
        func frame(_ spanID: Int64?) -> FrameRecord {
            FrameRecord(id: id, date: sample.date, chunkID: chunk.record.id, chunkIndex: index, windowSpanID: spanID)
        }
        let commit: Library.ActivityCommit
        do {
            commit = try await library.insert(frame(observed?.spanID), observedUnder: observed?.commit)
        } catch is Library.ActivityWriteLost {
            // The transaction rolled back while the encoder took the image.
            // The movie already has it. Retry only its row, with a committed ID.
            guard let restored = try await observed?.afterRollbackIfNeeded() else { throw Library.ActivityWriteLost() }
            commit = try await library.insert(frame(restored.spanID))
        }
        sample.outcome.inserted(in: commit)
        commit.whenEnded { [frames] loss in
            if let loss { frames.lost(loss) } else { frames.saved(capturedAt: moment) }
        }
        indexer.enqueue(
            frameID: id, displayID: sample.displayID, pixelBuffer: sample.pixelBuffer,
            frontWindow: window?.frame.map { Self.unitRect(of: $0, in: CGDisplayBounds(sample.displayID)) }
        )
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
    /// full, too old, or no longer matches the display's size, or when its encoder stopped
    /// answering another display's: then nothing of it is lost, and the next goes on with the
    /// other encoder.
    private func chunk(for sample: CaptureSample, at captured: Duration) async throws -> OpenChunk {
        let (width, height) = sample.pixelBuffer.withUnsafeBuffer { (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) }
        if let open = openChunks[sample.displayID] {
            let isReusable = open.writer.width == width && open.writer.height == height
                && open.writer.frameCount < Self.maximumChunkFrameCount
                && captured < open.deadline && open.writer.encoderAnswers
                && sample.date >= open.record.startDate
                && sample.date.timeIntervalSince(open.record.startDate) < Self.maximumChunkDuration
            if isReusable { return open }
            await sealChunk(of: sample.displayID)
        }
        // With no encoder to write it, a movie is not begun.
        _ = try encoders.available()
        let id = nextChunkID
        nextChunkID += 1
        let record = ChunkRecord(
            id: id, relativePath: library.location.chunkRelativePath(id: id, startDate: sample.date),
            displayID: sample.displayID, width: width, height: height, startDate: sample.date, scale: sample.scale
        )
        // The row is on the disk before the file is made (`Library.insert`).
        try await library.insert(record)
        let writer: ChunkWriter
        do {
            writer = try await ChunkWriter(url: library.location.chunkURL(relativePath: record.relativePath), width: width, height: height, encoders: encoders, store: storeFrame)
        } catch {
            await library.finish(record, holding: (0, 0))
            throw error
        }
        let open = OpenChunk(record: record, writer: writer, deadline: captured + .seconds(Self.maximumChunkDuration))
        openChunks[sample.displayID] = open
        return open
    }

    private func sealChunk(of displayID: CGDirectDisplayID) async {
        guard let open = openChunks.removeValue(forKey: displayID) else { return }
        do {
            await library.finish(open.record, holding: (open.writer.frameCount, try await open.writer.finish()))
        } catch {
            // The frames that reached the disk before the failure stay. The others are lost.
            logger.error("Failed to finish chunk \(open.record.id): \(error.localizedDescription)")
            frames.lost(error)
            await library.finish(open.record, holding: nil)
        }
        // The frames of a sealed chunk that were let go are read from it, and its pictures are
        // looked at in one pass. A chunk that could not be sealed yet is done with the frames
        // that wait, once it is.
        chunkWasSealed(open.record.startDate)
        pictureIndexer?.chunkWasSealed(startingAt: open.record.startDate)
        frames.tellIfChanged()
    }

    /// Seals the finished chunks that could not be sealed before.
    private func sealFinishedChunks() async {
        await library.sealFinishedChunks()
        frames.tellIfChanged()
    }
}
