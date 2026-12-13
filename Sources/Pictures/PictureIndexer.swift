import CoreVideo
import OSLog

/// Finds the pictures of captured frames in the background and stores a vector for each.
///
/// It works like the text indexer, on a `FrameWorkQueue`: one frame at a time, the newest
/// first, at background priority; when frames arrive faster than they can be done, the older
/// ones are let go and stay not looked at, and those are done later from their chunks, a
/// chunk at a time.
actor PictureIndexer {
    private struct Job: Sendable {
        let frameID: Int64
        let pixelBuffer: CVReadOnlyPixelBuffer
    }

    /// Only this many captured frames are held in memory to be looked at; older ones are let go.
    private static let maximumPendingJobCount = 2

    private let library: Library
    private let encoder: PictureEncoder
    private let queue: FrameWorkQueue<Job>
    private let logger = Logger(subsystem: "Pictures", category: "PictureIndexer")

    init(library: Library, encoder: PictureEncoder, clock: any Clock<Duration>) {
        self.library = library
        self.encoder = encoder
        queue = FrameWorkQueue(maximumCapturedCount: Self.maximumPendingJobCount, clock: clock)
        queue.start(
            captured: { [weak self] job in await self?.index(job) },
            waiting: { [weak self] limit, batch, shouldStop in
                await self?.lookAtWaitingFrames(limit: limit, batch: batch, shouldStop: shouldStop) ?? .finished
            }
        )
    }

    nonisolated var isSupported: Bool { encoder.isSupported }

    nonisolated func enqueue(frameID: Int64, pixelBuffer: CVReadOnlyPixelBuffer) {
        guard isSupported else { return }
        queue.enqueue(Job(frameID: frameID, pixelBuffer: pixelBuffer))
    }

    /// Does the stored frames that were not looked at yet, by chunk, newest first, between newly
    /// captured frames, until none is left. Returns `false` when it stopped before that:
    /// the models or the library failed, `shouldDefer` returned `true`, or the frames were
    /// given up.
    nonisolated func lookAtWaitingFrames(shouldDefer: @escaping @Sendable () -> Bool = { false }) async -> Bool {
        await queue.doWaitingFrames(shouldDefer: shouldDefer)
    }

    /// Has the frames captured since `date` done at user-initiated priority until `lower()`, those
    /// that wait in the library too, for someone who looks for what was just recorded.
    /// Returns `true` once none of them waits in the library, `false` when that cannot be
    /// said: the models or the library failed, the frames were given up, or the raise ended before.
    nonisolated func raise(since date: Date) async -> Bool {
        await queue.raise(since: date)
    }

    /// Ends the raise: frames are done at background priority again.
    nonisolated func lower() {
        queue.lower()
    }

    /// Gives up the frames that wait, and stops the frame in work before its next step. They
    /// stay not looked at, and are done later from their chunks; frames enqueued from here on
    /// are done as before.
    nonisolated func giveUpWaitingFrames() {
        queue.giveUp()
    }

    /// Returns once every frame enqueued so far has been done, or given up.
    nonisolated func drain() async {
        await queue.drain()
    }

    private func index(_ job: Job) async {
        guard !Task.isCancelled, isSupported else { return }
        do {
            try await store(job.pixelBuffer, forFrame: job.frameID)
        } catch {
            if !Task.isCancelled { logger.error("Could not store the pictures of a captured frame: \(error.localizedDescription)") }
        }
    }

    private func lookAtWaitingFrames(limit: Int, batch: FrameWorkQueue<Job>.Batch, shouldStop: @Sendable () -> Bool) async -> FrameWorkQueue<Job>.BatchOutcome {
        do {
            return try await lookAtBatch(limit: limit, batch: batch, shouldStop: shouldStop)
        } catch {
            // A failed state write leaves the same frame waiting. Do not select it again in this run.
            if !Task.isCancelled { logger.error("Could not read or store the picture state of stored frames: \(error.localizedDescription)") }
            return .failed
        }
    }

    private func lookAtBatch(limit: Int, batch: FrameWorkQueue<Job>.Batch, shouldStop: @Sendable () -> Bool) async throws -> FrameWorkQueue<Job>.BatchOutcome {
        guard isSupported else { return .finished }
        let waiting = try await library.framesAwaitingPictures(limit: limit, since: batch.since, skipping: batch.skipped)
        guard let chunk = waiting.first?.chunkRelativePath else { return .finished }
        let ids = Dictionary(uniqueKeysWithValues: waiting.map { ($0.chunkIndex, $0.id) })
        let frames: ChunkFrames
        do {
            frames = try await ChunkFrames(waiting.map(\.chunkIndex), ofChunkAt: library.location.chunkURL(relativePath: chunk))
        } catch {
            if Task.isCancelled { return .continuing }
            logger.error("Could not decode a stored chunk, whose frames' pictures are given up on: \(error.localizedDescription)")
            try await library.setPictureState(.unreadable, forFrames: waiting.map(\.id), readFrom: chunk)
            return .continuing
        }
        while !shouldStop() {
            let next: (index: Int, pixelBuffer: CVReadOnlyPixelBuffer)?
            do {
                next = try await frames.next()
            } catch {
                if Task.isCancelled { return .continuing }
                logger.error("Could not decode a stored chunk, whose remaining frames' pictures are given up on: \(error.localizedDescription)")
                next = nil
            }
            guard let next, let id = ids[next.index] else {
                // The file holds no more of the frames: they cannot be looked at.
                try await library.setPictureState(.unreadable, forFrames: frames.missing.compactMap { ids[$0] }, readFrom: chunk)
                return .continuing
            }
            guard try await store(next.pixelBuffer, forFrame: id) else { return isSupported ? .skipped(id) : .finished }
        }
        return .continuing
    }

    /// Only an unreadable image is given up. A model or library failure leaves the frame
    /// waiting. Only a model failure counts towards a delay before the next attempt.
    @discardableResult
    private func store(_ buffer: CVReadOnlyPixelBuffer, forFrame frameID: Int64) async throws -> Bool {
        try Task.checkCancellation()
        guard let screen = try? PixelImage(buffer) else {
            try await library.setPictureState(.unreadable, forFrame: frameID)
            return true
        }
        let cuts: [PictureEncoder.Cut]
        do {
            cuts = try await encoder.cuts(of: screen)
        } catch {
            modelFailed(error, operation: "find pictures")
            return false
        }
        try Task.checkCancellation()
        // A picture that is already stored, from an earlier frame, is not encoded again.
        let known = try await library.knownPictures(amongHashes: cuts.map(\.hash))
        var new: [(hash: Data, input: PixelImage)] = []
        for cut in cuts where !known.contains(cut.hash) && !new.contains(where: { $0.hash == cut.hash }) { new.append((cut.hash, cut.input)) }
        let vectors: [[Float]]
        do {
            vectors = try await encoder.vectors(for: new.map(\.input))
        } catch {
            modelFailed(error, operation: "encode pictures")
            return false
        }
        // A frame of known pictures proves nothing about a failed encoder.
        if !new.isEmpty { queue.modelSucceeded() }
        try Task.checkCancellation()
        let stored = Dictionary(uniqueKeysWithValues: zip(new.map(\.hash), vectors.map(encoder.model.vectorRanges.coded)))
        try await library.setPictures(cuts.map { FramePicture(hash: $0.hash, vector: stored[$0.hash], box: $0.box) }, forFrame: frameID)
        return true
    }

    private func modelFailed(_ error: any Error, operation: String) {
        guard !Task.isCancelled else { return }
        if isSupported { queue.modelFailed() }
        let failure = error as NSError
        logger.error("Could not \(operation, privacy: .public): \(failure.domain, privacy: .public) \(failure.code, privacy: .public) \(failure.localizedDescription)")
    }
}
