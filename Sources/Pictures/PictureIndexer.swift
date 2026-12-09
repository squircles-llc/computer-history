import CoreVideo
import OSLog
import Synchronization

/// Finds the pictures of captured frames in the background and stores a vector for each.
///
/// It works like the text indexer: one frame at a time at low priority; when frames arrive
/// faster than they can be done, new ones are skipped and stay not looked at, and those are
/// done later from their chunks, a few at a time, while nothing new is waiting.
actor PictureIndexer {
    private struct Job: Sendable {
        let frameID: Int64
        let pixelBuffer: CVReadOnlyPixelBuffer
    }

    private enum Command: Sendable {
        case index(Job)
        case lookAtWaitingFrames(limit: Int)
        case drain(CheckedContinuation<Void, Never>)
    }

    /// Frames waiting beyond this are skipped rather than queued without bound.
    private static let maximumPendingJobCount = 2

    private let library: Library
    private let encoder: PictureEncoder
    /// Decodes stored frames, for the ones that were passed over.
    private let imageProvider: FrameImageProvider?
    private let commands: AsyncStream<Command>.Continuation
    private let pendingJobCount = Atomic<Int>(0)
    private var isPrepared = false
    private let logger = Logger(subsystem: "Pictures", category: "PictureIndexer")

    init(library: Library, encoder: PictureEncoder, imageProvider: FrameImageProvider? = nil) {
        self.library = library
        self.encoder = encoder
        self.imageProvider = imageProvider
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                switch command {
                case .index(let job):
                    await self?.index(job)
                case .lookAtWaitingFrames(let limit):
                    await self?.lookAtWaitingFrames(limit: limit)
                case .drain(let continuation):
                    continuation.resume()
                }
            }
        }
    }

    nonisolated func enqueue(frameID: Int64, pixelBuffer: CVReadOnlyPixelBuffer) {
        guard pendingJobCount.load(ordering: .relaxed) < Self.maximumPendingJobCount else { return }
        pendingJobCount.add(1, ordering: .relaxed)
        commands.yield(.index(Job(frameID: frameID, pixelBuffer: pixelBuffer)))
    }

    /// Does up to `limit` stored frames that were not looked at yet, newest first. It stops
    /// as soon as a newly captured frame waits: those come first.
    nonisolated func lookAtWaitingFrames(limit: Int) {
        commands.yield(.lookAtWaitingFrames(limit: limit))
    }

    /// Returns once every frame enqueued so far has been done.
    nonisolated func drain() async {
        await withCheckedContinuation { commands.yield(.drain($0)) }
    }

    private func index(_ job: Job) async {
        defer { pendingJobCount.subtract(1, ordering: .relaxed) }
        guard let screen = try? PixelImage(job.pixelBuffer) else {
            try? await library.setPictureState(.unreadable, forFrame: job.frameID)
            return
        }
        await store(picturesOf: screen, forFrame: job.frameID)
    }

    private func lookAtWaitingFrames(limit: Int) async {
        guard let imageProvider, (try? await prepare()) != nil,
              let waiting = try? await library.framesAwaitingPictures(limit: limit) else { return }
        for frame in waiting {
            guard pendingJobCount.load(ordering: .relaxed) == 0 else { return }
            guard let image = try? await imageProvider.image(for: frame) else {
                try? await library.setPictureState(.unreadable, forFrame: frame.id)
                continue
            }
            // When the models fail, the rest of the batch would fail the same way.
            guard await store(picturesOf: PixelImage(image), forFrame: frame.id) else { return }
        }
    }

    /// Vectors of another model cannot be compared with this one's: they go before the first is stored.
    private func prepare() async throws {
        guard !isPrepared else { return }
        try await library.preparePictures(forModel: encoder.model.identifier)
        isPrepared = true
    }

    /// Stores the pictures of a frame. A failure is the models' or the library's, not the
    /// frame's: the frame stays not looked at, to be done later.
    @discardableResult
    private func store(picturesOf screen: PixelImage, forFrame frameID: Int64) async -> Bool {
        do {
            try await storeThrowing(picturesOf: screen, forFrame: frameID)
            return true
        } catch {
            logger.error("Could not find the pictures of a frame: \(error.localizedDescription)")
            return false
        }
    }

    private func storeThrowing(picturesOf screen: PixelImage, forFrame frameID: Int64) async throws {
        try await prepare()
        let cuts = try await encoder.cuts(of: screen)
        // A picture that is already stored, from an earlier frame, is not encoded again.
        let known = try await library.knownPictures(amongHashes: cuts.map(\.hash))
        var new: [(hash: Data, input: PixelImage)] = []
        for cut in cuts where !known.contains(cut.hash) && !new.contains(where: { $0.hash == cut.hash }) { new.append((cut.hash, cut.input)) }
        let vectors = try await encoder.vectors(for: new.map(\.input))
        let stored = Dictionary(uniqueKeysWithValues: zip(new.map(\.hash), vectors.map(PictureIndex.stored)))
        try await library.setPictures(cuts.map { FramePicture(hash: $0.hash, vector: stored[$0.hash], box: $0.box) }, forFrame: frameID)
    }
}
