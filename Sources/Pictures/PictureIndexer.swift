import CoreVideo
import OSLog

/// Finds the pictures of captured frames in the background and stores a vector for each.
///
/// The frames are looked at from their chunk, in one pass once the chunk is sealed: until then
/// no search can show them. The models take several hundred megabytes while loaded, so they are
/// loaded for a pass and not for as long as the screen is recorded. A pass works like that of the
/// text indexer, on a `FrameWorkQueue`: one frame at a time, the chunk of the newest first, at
/// background priority. A frame whose pass failed or was given up stays not looked at, and is done later.
actor PictureIndexer {
    private let library: Library
    private let encoder: PictureEncoder
    /// No frame is given to it as it is captured.
    private let queue: FrameWorkQueue<Never>
    private let logger = Logger(subsystem: "Pictures", category: "PictureIndexer")

    init(library: Library, encoder: PictureEncoder, clock: any Clock<Duration>) {
        self.library = library
        self.encoder = encoder
        queue = FrameWorkQueue(maximumCapturedCount: 0, clock: clock)
        queue.start(
            captured: { (_: Never) in },
            waiting: { [weak self] limit, batch, shouldStop in
                await self?.lookAtWaitingFrames(limit: limit, batch: batch, shouldStop: shouldStop) ?? .finished
            }
        )
    }

    nonisolated var isSupported: Bool { encoder.isSupported }

    /// Has the frames captured since `date` looked at, now that a chunk that holds them is sealed.
    /// Returns at once.
    nonisolated func chunkWasSealed(startingAt date: Date) {
        guard isSupported else { return }
        queue.beginWaitingFrames(since: date)
    }

    /// Does the stored frames that were not looked at yet, by chunk, newest first, until none
    /// is left. Returns `false` when it stopped before that: the models or the library failed,
    /// `shouldDefer` returned `true`, or the frames were given up.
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
    /// stay not looked at, and are done later.
    nonisolated func giveUpWaitingFrames() {
        queue.giveUp()
    }

    /// Returns once the piece of work in work has ended, or been given up.
    nonisolated func drain() async {
        await queue.drain()
    }

    private func lookAtWaitingFrames(limit: Int, batch: FrameWorkQueue<Never>.Batch, shouldStop: @Sendable () -> Bool) async -> FrameWorkQueue<Never>.BatchOutcome {
        do {
            return try await lookAtBatch(limit: limit, batch: batch, shouldStop: shouldStop)
        } catch {
            // A failed state write leaves the same frame waiting. Do not select it again in this run.
            if !Task.isCancelled { logger.error("Could not read or store the picture state of stored frames: \(error.localizedDescription)") }
            return .failed
        }
    }

    private func lookAtBatch(limit: Int, batch: FrameWorkQueue<Never>.Batch, shouldStop: @Sendable () -> Bool) async throws -> FrameWorkQueue<Never>.BatchOutcome {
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
        // The frame looked at before, in the order of the chunk: its regions hold for the next where little changed.
        var previous: Seen?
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
            guard let seen = try await store(next.pixelBuffer, forFrame: id, after: previous) else { return isSupported ? .skipped(id) : .finished }
            previous = seen.screen.map { Seen(screen: $0, regions: seen.regions) }
        }
        return .continuing
    }

    /// A frame looked at: what its screen showed, and the regions of its pictures.
    private struct Seen {
        let screen: ScreenChange
        let regions: [PixelRegion]
    }

    /// Only an unreadable image is given up. A model or library failure leaves the frame
    /// waiting, and returns `nil`. Only a model failure counts towards a delay before the next attempt.
    /// The finder runs only when the frame `previous` does not show the same pictures (`ScreenChange`).
    /// - Returns: The frame as seen, without its screen when it was unreadable.
    private func store(_ buffer: CVReadOnlyPixelBuffer, forFrame frameID: Int64, after previous: Seen?) async throws -> (screen: ScreenChange?, regions: [PixelRegion])? {
        try Task.checkCancellation()
        guard let screen = try? PixelImage(buffer) else {
            try await library.setPictureState(.unreadable, forFrame: frameID)
            return (nil, [])
        }
        let change = ScreenChange(screen)
        let regions: [PixelRegion]
        if let previous, change.keepsRegions(previous.regions, of: previous.screen) {
            regions = previous.regions
        } else {
            do {
                regions = try await encoder.regions(of: screen)
            } catch {
                modelFailed(error, operation: "find pictures")
                return nil
            }
        }
        let cuts = encoder.cuts(of: screen, in: regions)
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
            return nil
        }
        // A frame of known pictures proves nothing about a failed encoder.
        if !new.isEmpty { queue.modelSucceeded() }
        try Task.checkCancellation()
        let stored = Dictionary(uniqueKeysWithValues: zip(new.map(\.hash), vectors.map(encoder.model.vectorRanges.coded)))
        try await library.setPictures(cuts.map { FramePicture(hash: $0.hash, vector: stored[$0.hash], box: $0.box) }, forFrame: frameID)
        return (change, regions)
    }

    private func modelFailed(_ error: any Error, operation: String) {
        guard !Task.isCancelled else { return }
        if isSupported { queue.modelFailed() }
        let failure = error as NSError
        logger.error("Could not \(operation, privacy: .public): \(failure.domain, privacy: .public) \(failure.code, privacy: .public) \(failure.localizedDescription)")
    }
}
