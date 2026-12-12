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
    private let queue = FrameWorkQueue<Job>(maximumCapturedCount: PictureIndexer.maximumPendingJobCount)
    private let logger = Logger(subsystem: "Pictures", category: "PictureIndexer")

    init(library: Library, encoder: PictureEncoder) {
        self.library = library
        self.encoder = encoder
        queue.start(
            captured: { [weak self] job in await self?.index(job) },
            waiting: { [weak self] limit, since, shouldStop in
                await self?.lookAtWaitingFrames(limit: limit, since: since, shouldStop: shouldStop) ?? .finished
            }
        )
    }

    nonisolated func enqueue(frameID: Int64, pixelBuffer: CVReadOnlyPixelBuffer) {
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
        guard !Task.isCancelled else { return }
        guard let screen = try? PixelImage(job.pixelBuffer) else {
            try? await library.setPictureState(.unreadable, forFrame: job.frameID)
            return
        }
        await store(picturesOf: screen, forFrame: job.frameID)
    }

    private func lookAtWaitingFrames(limit: Int, since: Date?, shouldStop: @Sendable () -> Bool) async -> FrameWorkQueue<Job>.BatchOutcome {
        let waiting: [FrameReference]
        do {
            waiting = try await library.framesAwaitingPictures(limit: limit, since: since)
        } catch {
            logger.error("Could not look up the frames whose pictures are to be found: \(error.localizedDescription)")
            return .failed
        }
        guard let chunk = waiting.first?.chunkRelativePath else { return .finished }
        let ids = Dictionary(uniqueKeysWithValues: waiting.map { ($0.chunkIndex, $0.id) })
        let frames: ChunkFrames
        do {
            frames = try await ChunkFrames(waiting.map(\.chunkIndex), ofChunkAt: library.location.chunkURL(relativePath: chunk))
        } catch {
            if Task.isCancelled { return .continuing }
            logger.error("Could not decode a stored chunk, whose frames' pictures are given up on: \(error.localizedDescription)")
            try? await library.setPictureState(.unreadable, forFrames: waiting.map(\.id), readFrom: chunk)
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
                try? await library.setPictureState(.unreadable, forFrames: frames.missing.compactMap { ids[$0] }, readFrom: chunk)
                return .continuing
            }
            guard let screen = try? PixelImage(next.pixelBuffer) else {
                try? await library.setPictureState(.unreadable, forFrame: id)
                continue
            }
            // When the models fail, the rest of the batch would fail the same way.
            guard await store(picturesOf: screen, forFrame: id) else { return Task.isCancelled ? .continuing : .failed }
        }
        return .continuing
    }

    /// Stores the pictures of a frame. A failure is the models' or the library's, not the
    /// frame's: the frame stays not looked at, to be done later.
    @discardableResult
    private func store(picturesOf screen: PixelImage, forFrame frameID: Int64) async -> Bool {
        do {
            try await storeThrowing(picturesOf: screen, forFrame: frameID)
            return true
        } catch is CancellationError {
            return false
        } catch {
            logger.error("Could not find the pictures of a frame: \(error.localizedDescription)")
            return false
        }
    }

    private func storeThrowing(picturesOf screen: PixelImage, forFrame frameID: Int64) async throws {
        // Each step first checks that the work was not given up; a frame given up stays waiting.
        try Task.checkCancellation()
        let cuts = try await encoder.cuts(of: screen)
        try Task.checkCancellation()
        // A picture that is already stored, from an earlier frame, is not encoded again.
        let known = try await library.knownPictures(amongHashes: cuts.map(\.hash))
        var new: [(hash: Data, input: PixelImage)] = []
        for cut in cuts where !known.contains(cut.hash) && !new.contains(where: { $0.hash == cut.hash }) { new.append((cut.hash, cut.input)) }
        let vectors = try await encoder.vectors(for: new.map(\.input))
        try Task.checkCancellation()
        let stored = Dictionary(uniqueKeysWithValues: zip(new.map(\.hash), vectors.map(encoder.model.vectorRanges.coded)))
        try await library.setPictures(cuts.map { FramePicture(hash: $0.hash, vector: stored[$0.hash], box: $0.box) }, forFrame: frameID)
    }
}
