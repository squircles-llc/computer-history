import CoreVideo
import OSLog
import Synchronization

/// Turns captured samples into library records: encodes each frame into its display's
/// current chunk, notes which window was in front, and hands it to the text indexer.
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
        var lastInChunk: CaptureSample.Outcome?
    }

    private struct FinishedChunk {
        let record: ChunkRecord
        let frameCount: Int
        let byteCount: Int64
    }

    /// A chunk is sealed once it holds this many frames or has been open this long.
    private static let maximumChunkFrameCount = 150
    private static let maximumChunkDuration: TimeInterval = 300
    /// Samples waiting beyond this are dropped rather than queued without bound.
    private static let maximumPendingSampleCount = 4
    /// How long after a finished chunk could not be sealed it is tried again.
    private static let sealRetryDelay: Duration = .seconds(10)

    /// Chunk age does not run backward if the system date changes.
    private nonisolated let elapsed: @Sendable () -> Duration
    private let library: Library
    private let indexer: TextIndexer
    /// Absent while the picture models are not installed.
    private var pictureIndexer: PictureIndexer?
    private let frontWindow: @Sendable (Date) -> Task<FrontWindow.Observation, Never>
    private let work: OrderedTasks
    /// A sample counts as unreadable as soon as it is submitted, including a late sample
    /// taken before a recent seal. A scroll to any earlier moment can skip the queue.
    private struct Pending {
        var count = 0
        var earliest = Date.distantFuture
        var nextDeadline: Duration?
        var overdueSeal: Task<Void, Never>?
    }
    private let pending = Mutex(Pending())
    nonisolated var unreadableFrom: Date { pending.withLock { $0.earliest } }
    private let logger = Logger(subsystem: "Capture", category: "CapturePipeline")
    /// Whether frames are stored, and why not.
    nonisolated enum Storage: Equatable, Sendable {
        case storing
        /// A frame could not be stored, for the reason its error says, if it says one, and no
        /// later one is known to be saved, or a finished chunk is not sealed.
        case notStoring(StorageFailure?)
    }

    /// Called when `storage` changes.
    private let storageObserver = Mutex<(@Sendable (Storage) -> Void)?>(nil)
    private var storage = Storage.storing {
        didSet {
            guard storage != oldValue else { return }
            storageObserver.withLock { $0 }?(storage)
        }
    }

    private var nextChunkID: Int64
    private var nextFrameID: Int64
    private var openChunks: [CGDirectDisplayID: OpenChunk] = [:]
    /// A frame stored is saved only once the transaction that holds it is committed. The last
    /// frame of each transaction whose end has not been told here, by a number of its own.
    private var lastFrames: [Int: Int64] = [:]
    private var transaction: (commit: Library.ActivityCommit?, number: Int) = (nil, 0)
    private var lastSavedFrame: Int64 = 0
    /// The last frame taken when storing failed. Later frames that are stored say nothing, on
    /// a full disk for one, until a commit saves one of them.
    private var lastFrameAtFailure: Int64?
    /// The chunks whose movies are finished and whose rows do not say so yet. Their frames
    /// cannot be read until they do.
    private var unsealedChunks: [FinishedChunk] = []
    private var sealRetry: Duration?

    /// - Parameter frontWindow: Reports the window in front at the time a sample was taken.
    init(
        library: Library, indexer: TextIndexer, seeds: IdentifierSeeds, clock: some Clock<Duration>,
        work: OrderedTasks = OrderedTasks(priority: .utility), frontWindow: @escaping @Sendable (Date) -> Task<FrontWindow.Observation, Never>
    ) {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        self.library = library
        self.indexer = indexer
        self.work = work
        self.frontWindow = frontWindow
        nextChunkID = seeds.chunk + 1
        nextFrameID = seeds.frame + 1
    }

    /// Sets who is told when frames stop being stored, why, and when they are stored again.
    nonisolated func observeStorage(_ observer: @escaping @Sendable (Storage) -> Void) {
        storageObserver.withLock { $0 = observer }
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
        let observation = frontWindow(sample.date)
        work.add { await self.store(sample, at: captured, observation: observation) }
    }

    /// Has the pictures of the frames to come found by `indexer`, or by nobody.
    func setPictureIndexer(_ indexer: PictureIndexer?) {
        pictureIndexer = indexer
    }

    /// Finishes the open chunks holding frames through the requested date, all by default.
    /// The samples submitted before it are stored first, at the priority of the caller.
    nonisolated func seal(through date: Date = .distantFuture) async {
        guard date >= unreadableFrom else { return }
        await work.add { await self.sealOpenChunks(through: date) }.value
    }

    /// A display can stop changing before the last frame has been read. Check the age
    /// on turns the recorder already takes, without waiting on the writer or queuing
    /// another seal while it is busy. A background read can wait for the same seal.
    @discardableResult
    nonisolated func sealOverdue() -> Task<Void, Never>? {
        pending.withLock { pending in
            guard let deadline = pending.nextDeadline, elapsed() >= deadline else { return nil }
            if let seal = pending.overdueSeal { return seal }
            // OrderedTasks only submits work under its lock. The work itself, including
            // clearing this task, takes the pending lock after submission.
            let seal = work.add { await self.sealOverdueChunks() }
            pending.overdueSeal = seal
            return seal
        }
    }

    private func sealOverdueChunks() async {
        // A second display can reach its deadline while the first writer finishes.
        while let oldest = openChunks.min(by: { $0.value.deadline < $1.value.deadline }), oldest.value.deadline <= elapsed() {
            await sealChunk(of: oldest.key)
        }
        if let sealRetry, sealRetry <= elapsed() { await sealFinishedChunks() }
        updateUnreadableFrom()
        pending.withLock { $0.overdueSeal = nil }
    }

    private func store(_ sample: CaptureSample, at captured: Duration, observation: Task<FrontWindow.Observation, Never>) async {
        pending.withLock { $0.count -= 1 }
        defer { updateUnreadableFrom() }
        guard case .observed(let window) = await observation.value else {
            sample.outcome.fail()
            return
        }
        do {
            try await record(sample, at: captured, window: window)
        } catch {
            sample.outcome.fail()
            logger.error("Failed to record frame: \(error.localizedDescription)")
            storingFailed(error, at: nextFrameID - 1)
        }
    }

    private func storingFailed(_ error: any Error, at lastFrame: Int64) {
        lastFrameAtFailure = max(lastFrameAtFailure ?? 0, lastFrame)
        storage = .notStoring(StorageFailure(error))
    }

    /// The frames of a transaction are saved, or lost with the error that undid it.
    private func transactionEnded(_ number: Int, undoneBy loss: (any Error)?) {
        guard let lastFrame = lastFrames.removeValue(forKey: number) else { return }
        if let loss {
            // It can be told late, after a later frame was saved.
            if lastFrame > lastSavedFrame { storingFailed(loss, at: lastFrame) }
            return
        }
        lastSavedFrame = max(lastSavedFrame, lastFrame)
        if let lastFrameAtFailure, lastSavedFrame > lastFrameAtFailure {
            self.lastFrameAtFailure = nil
            if unsealedChunks.isEmpty { storage = .storing }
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
        if !unsealedChunks.isEmpty { await sealFinishedChunks() }
        updateUnreadableFrom()
    }

    /// Only this ordered work can change the open chunks. A sample submitted during
    /// that work can move the boundary back. Leave it there until the last one is stored.
    private func updateUnreadableFrom() {
        let earliest = (openChunks.values.map(\.record.startDate) + unsealedChunks.map(\.record.startDate)).min() ?? .distantFuture
        let deadline = (openChunks.values.map(\.deadline) + (sealRetry.map { [$0] } ?? [])).min()
        pending.withLock {
            if $0.count == 0 { $0.earliest = earliest }
            $0.nextDeadline = deadline
        }
    }

    private func record(_ sample: CaptureSample, at captured: Duration, window: FrontWindow?) async throws {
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
        sample.outcome.inserted(in: commit, at: index)
        if commit !== transaction.commit {
            let number = transaction.number + 1
            transaction = (commit, number)
            commit.whenEnded { [weak self] loss in
                guard let self else { return }
                work.add { await self.transactionEnded(number, undoneBy: loss) }
            }
        }
        lastFrames[transaction.number] = id
        // All seals run on the same ordered queue, so this is still the chunk we appended to.
        openChunks[sample.displayID]?.lastInChunk = sample.outcome
        indexer.enqueue(
            frameID: id, displayID: sample.displayID, pixelBuffer: sample.pixelBuffer,
            frontWindow: window?.frame.map { Self.unitRect(of: $0, in: CGDisplayBounds(sample.displayID)) }
        )
        pictureIndexer?.enqueue(frameID: id, pixelBuffer: sample.pixelBuffer)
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
    private func chunk(for sample: CaptureSample, at captured: Duration) async throws -> OpenChunk {
        let (width, height) = sample.pixelBuffer.withUnsafeBuffer { (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) }
        if let open = openChunks[sample.displayID] {
            let isReusable = open.writer.width == width && open.writer.height == height
                && open.writer.frameCount < Self.maximumChunkFrameCount
                && captured < open.deadline
                && sample.date >= open.record.startDate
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
        // A deferred launch sweep can run as soon as the writer creates its file.
        try await library.insert(record)
        let writer: ChunkWriter
        do {
            writer = try await ChunkWriter(url: library.location.chunkURL(relativePath: record.relativePath), width: width, height: height)
        } catch {
            unsealedChunks.append(FinishedChunk(record: record, frameCount: 0, byteCount: 0))
            await sealFinishedChunks()
            throw error
        }
        let open = OpenChunk(record: record, writer: writer, deadline: captured + .seconds(Self.maximumChunkDuration))
        openChunks[sample.displayID] = open
        return open
    }

    private func sealChunk(of displayID: CGDirectDisplayID) async {
        guard let open = openChunks.removeValue(forKey: displayID) else { return }
        var frameCount = open.writer.frameCount
        let byteCount: Int64
        do {
            byteCount = try await open.writer.finish()
        } catch {
            // The frames that reached the disk before the failure stay. The others are lost,
            // which the frames recorded until then did not tell.
            logger.error("Failed to finish chunk \(open.record.id): \(error.localizedDescription)")
            storingFailed(error, at: nextFrameID - 1)
            (frameCount, byteCount) = await ChunkRecovery.measure(library.location.chunkURL(relativePath: open.record.relativePath))
            open.lastInChunk?.recovered(frameCount: frameCount)
        }
        unsealedChunks.append(FinishedChunk(record: open.record, frameCount: frameCount, byteCount: byteCount))
        await sealFinishedChunks()
    }

    /// Seals the finished chunks, also those that could not be sealed before.
    private func sealFinishedChunks() async {
        var failed: [FinishedChunk] = []
        for chunk in unsealedChunks {
            do {
                try await library.sealChunk(id: chunk.record.id, frameCount: chunk.frameCount, byteCount: chunk.byteCount)
            } catch let error as RecordingsDeletion {
                // The chunk held no frame and its row is gone. The library has its file listed.
                logger.error("Failed to remove the file of chunk \(chunk.record.id): \(error.localizedDescription)")
            } catch {
                logger.error("Failed to seal chunk \(chunk.record.id): \(error.localizedDescription)")
                storage = .notStoring(StorageFailure(error))
                failed.append(chunk)
            }
        }
        unsealedChunks = failed
        sealRetry = failed.isEmpty ? nil : elapsed() + Self.sealRetryDelay
        if failed.isEmpty, lastFrameAtFailure == nil { storage = .storing }
    }
}
