import CoreVideo
import OSLog

/// Finds the pictures of captured frames in the background and stores a vector for each.
///
/// The frames are looked at from their chunk, in one pass once the chunk is sealed: until then
/// no search can show them. The models take several hundred megabytes while loaded, so they are
/// loaded for a pass and not for as long as the screen is recorded. A pass works like that of the
/// text indexer, on a `FrameWorkQueue`: one chunk at a time, the newest first, at background
/// priority, and two of its frames at a time. A frame whose pass failed or was given up stays not looked at, and is done later.
/// So do the frames of a chunk that cannot be decoded now, until it is taken for one that cannot be read
/// (`ChunkDecodingFailures`).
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

    /// Gives up the frames that wait, and stops the frames in work before their next step. They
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
        // A chunk that failed is passed over until its pause has passed; its frames wait.
        if library.chunkDecoding.withLock({ $0.isPaused(chunk, at: .now) }) { return .skipped(waiting.map(\.id)) }
        do {
            // The chunk is read twice: first for the finder alone, then for the image encoder alone,
            // so that the two models are never loaded at once.
            guard let found = try await findRegions(in: chunk, ids: ids, shouldStop: shouldStop) else { return .continuing }
            if !found.looks.isEmpty, let stopped = try await encodeAndStore(found.looks, in: chunk, ids: ids, shouldStop: shouldStop) {
                guard case .failed(let frame) = stopped else { return .continuing }
                return isSupported ? .skipped([frame]) : .finished
            }
            if let failed = found.failed { return isSupported ? .skipped([failed]) : .finished }
            return .continuing
        } catch is ChunkNotDecodedNow {
            return .skipped(waiting.map(\.id))
        }
    }

    /// The chunk could not be decoded, and its frames wait for a later pass.
    private struct ChunkNotDecodedNow: Error {}

    /// Gives up the frames of a chunk that could not be decoded when it is taken for one that cannot be read,
    /// and throws `ChunkNotDecodedNow` otherwise.
    private func couldNotDecode(_ chunk: String, _ error: any Error, frames frameIDs: [Int64]) async throws {
        let lastSaved = await library.lastSaved
        guard library.chunkDecoding.withLock({ $0.failed(chunk, error, at: .now, lastSaved: lastSaved, pause: library.retryInterval) }) else {
            logger.error("Could not decode a stored chunk, whose frames' pictures are tried again later: \(error.localizedDescription)")
            throw ChunkNotDecodedNow()
        }
        logger.error("Could not decode a stored chunk, whose frames' pictures are given up on: \(error.localizedDescription)")
        if !frameIDs.isEmpty { try await library.setPictureState(.unreadable, forFrames: frameIDs, readFrom: chunk) }
    }

    /// What the second reading does with a frame.
    private enum Look {
        /// Cut the frame at these regions, and encode the cuts not stored before.
        case cut([PixelRegion])
        /// Give the frame the pictures of the frame at this place in the chunk, an earlier one that shows the same.
        case same(as: Int)
    }

    /// The first reading of a chunk: for each frame, by its place in the chunk, its regions, or the earlier frame whose
    /// pictures it shows. A frame shows the pictures of the last frame that was cut when `ScreenChange` finds that
    /// little changed since that frame and nothing near its regions: its regions hold, and its whole screen differs
    /// from that frame's by less than the 16-bit arithmetic of the image encoder moves a vector. Frames that cannot
    /// be read are given up here.
    ///
    /// The finder looks at `screensTogether` frames at a time while this goes on reading: only a frame on which little
    /// changed waits for the regions of the one before it.
    /// - Returns: The frames looked at, in the chunk's order, and the first frame whose finder failed, where the reading
    ///   stopped; `nil` when the chunk's frames were given up as it cannot be read. Throws `ChunkNotDecodedNow` when
    ///   it cannot be decoded now.
    private func findRegions(in chunk: String, ids: [Int: Int64], shouldStop: @Sendable () -> Bool) async throws -> (looks: [(index: Int, look: Look)], failed: Int64?)? {
        guard let frames = try await openFrames(ids.keys.sorted(), of: chunk, ids: ids) else { return nil }
        // Each frame looked at, with the earlier one whose pictures it shows, if it shows one's.
        var order: [(index: Int, shown: Int?)] = []
        var found = Found()
        // How many frames were given to the finder.
        var begun = 0
        // The last frame that is cut, in the order of the chunk.
        var cut: (index: Int, screen: ScreenChange)?
        try await withThrowingTaskGroup(of: (index: Int, regions: Result<[PixelRegion], any Error>).self) { group in
            while found.failure == nil, !shouldStop() {
                try Task.checkCancellation()
                guard let next = try await nextFrame(of: frames, in: chunk, ids: ids) else { break }
                guard let screen = try? PixelImage(next.pixelBuffer) else {
                    try await library.setPictureState(.unreadable, forFrame: next.id)
                    continue
                }
                let change = ScreenChange(screen)
                if let cut {
                    let changed = change.changedCells(since: cut.screen)
                    if ScreenChange.isSmall(changed) {
                        while found.regions[cut.index] == nil, found.failure == nil, let result = try await group.next() { found.add(result) }
                        guard let regions = found.regions[cut.index] else { break }
                        if change.keeps(regions, changed: changed) {
                            order.append((next.index, cut.index))
                            continue
                        }
                    }
                }
                let input = LayoutFinder.Input(screen), index = next.index
                while begun - found.count >= Self.screensTogether, let result = try await group.next() { found.add(result) }
                // The finder may have failed, or the pass been given up, during the wait.
                guard found.failure == nil, !Task.isCancelled, !shouldStop() else { break }
                order.append((index, nil))
                begun += 1
                cut = (index, change)
                group.addTask { [encoder] in
                    do { return (index, .success(try await encoder.regions(of: input))) } catch { return (index, .failure(error)) }
                }
            }
            for try await result in group { found.add(result) }
        }
        try Task.checkCancellation()
        if let failure = found.failure { modelFailed(failure.error, operation: "find pictures") }
        let looks: [(index: Int, look: Look)] = order.prefix { $0.index != found.failure?.index }.compactMap { index, shown in
            if let shown { return (index, .same(as: shown)) }
            return found.regions[index].map { (index, .cut($0)) }
        }
        return (looks, found.failure.flatMap { ids[$0.index] })
    }

    /// How many frames the finder looks at together. Its first part runs on the Neural Engine, one frame after the other, and its
    /// second, twice as long, on the processor: with two, neither waits for the other for long. A third would hold 50 MB more.
    private static let screensTogether = 2

    /// What the finder gave for the frames it is done with, by their places in the chunk.
    private struct Found {
        private(set) var regions: [Int: [PixelRegion]] = [:]
        /// The first frame, in the chunk's order, that the finder failed on.
        private(set) var failure: (index: Int, error: any Error)?
        private(set) var count = 0

        mutating func add(_ result: (index: Int, regions: Result<[PixelRegion], any Error>)) {
            count += 1
            switch result.regions {
            case .success(let regions): self.regions[result.index] = regions
            case .failure(let error): if failure.map({ result.index < $0.index }) ?? true { failure = (result.index, error) }
            }
        }
    }

    /// The second reading of a chunk: the frames to cut are cut and their cuts encoded where not stored before; each
    /// frame gets its pictures, in the chunk's order. The next frame is read and cut while one is encoded and stored.
    /// - Returns: `nil` once every frame is stored, or why it stopped before.
    private func encodeAndStore(_ looks: [(index: Int, look: Look)], in chunk: String, ids: [Int: Int64], shouldStop: @Sendable () -> Bool) async throws -> Stop? {
        let toCut = looks.compactMap { if case .cut = $0.look { $0.index } else { nil } }
        guard let frames = try await openFrames(toCut, of: chunk, ids: ids) else { return .stopped }
        // The cuts of the last frame that was cut: only the frames right after it show the same.
        var last: (index: Int, cuts: [PictureEncoder.Cut])?
        var decoded: (index: Int, id: Int64, pixelBuffer: CVReadOnlyPixelBuffer)?
        return try await withThrowingTaskGroup(of: (id: Int64, isStored: Bool).self) { group in
            // One frame is stored at a time, so that a picture that two of them show is encoded once.
            func failedFrame() async throws -> Int64? {
                guard let stored = try await group.next(), !stored.isStored else { return nil }
                return stored.id
            }
            reading: for (index, look) in looks {
                if shouldStop() { return try await failedFrame().map(Stop.failed) ?? .stopped }
                try Task.checkCancellation()
                guard let id = ids[index] else { continue }
                let cuts: [PictureEncoder.Cut]
                switch look {
                case .cut(let regions):
                    // The frames come in the chunk's order; one the file no longer holds is passed by.
                    while decoded.map({ $0.index < index }) ?? true {
                        do {
                            guard let next = try await nextFrame(of: frames, in: chunk, ids: ids) else { break reading }
                            decoded = next
                        } catch {
                            // The frame before is still stored.
                            _ = try await failedFrame()
                            throw error
                        }
                    }
                    guard let frame = decoded, frame.index == index else { continue }
                    guard let screen = try? PixelImage(frame.pixelBuffer) else {
                        try await library.setPictureState(.unreadable, forFrame: id)
                        continue
                    }
                    cuts = encoder.cuts(of: screen, in: regions)
                    last = (index, cuts)
                case .same(let earlier):
                    // When the earlier frame could not be cut after all, this one waits for the next pass.
                    guard let last, last.index == earlier else { continue }
                    cuts = last.cuts
                }
                if let failed = try await failedFrame() { return .failed(failed) }
                group.addTask { (id, try await self.store(cuts, forFrame: id)) }
            }
            return try await failedFrame().map(Stop.failed)
        }
    }

    private func openFrames(_ indexes: [Int], of chunk: String, ids: [Int: Int64]) async throws -> ChunkFrames? {
        do {
            return try await ChunkFrames(indexes, ofChunkAt: library.location.chunkURL(relativePath: chunk))
        } catch {
            if Task.isCancelled { return nil }
            try await couldNotDecode(chunk, error, frames: indexes.compactMap { ids[$0] })
            return nil
        }
    }

    /// The next frame, or `nil` once the file holds no more of them: those it does not hold are given up.
    private func nextFrame(of frames: ChunkFrames, in chunk: String, ids: [Int: Int64]) async throws -> (index: Int, id: Int64, pixelBuffer: CVReadOnlyPixelBuffer)? {
        let next: (index: Int, pixelBuffer: CVReadOnlyPixelBuffer)?
        do {
            next = try await frames.next()
            if next == nil { library.chunkDecoding.withLock { $0.succeeded(chunk, decoded: frames.isDecoded, at: .now) } }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Given up, the frames not decoded yet are unreadable with those the file does not hold.
            try await couldNotDecode(chunk, error, frames: [])
            next = nil
        }
        guard let next, let id = ids[next.index] else {
            try await library.setPictureState(.unreadable, forFrames: frames.missing.compactMap { ids[$0] }, readFrom: chunk)
            return nil
        }
        return (next.index, id, next.pixelBuffer)
    }

    /// Why the second reading of a chunk ended before its last frame.
    private enum Stop {
        /// It was asked to stop, or the chunk's frames were given up as it cannot be read.
        case stopped
        /// The models or the library failed on this frame, which waits.
        case failed(Int64)
    }

    /// Encodes the cuts of a frame that are not stored yet, and stores the frame's pictures.
    /// A model or library failure leaves the frame waiting, and returns `false`. Only a model
    /// failure counts towards a delay before the next attempt.
    private func store(_ cuts: [PictureEncoder.Cut], forFrame frameID: Int64) async throws -> Bool {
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
