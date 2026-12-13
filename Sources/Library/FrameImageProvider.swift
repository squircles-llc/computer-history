import AVFoundation
import CoreGraphics

/// Decodes the image of one recorded frame from its chunk, for what shows a frame: the
/// timeline, search results. Work that goes through many frames reads them a chunk at a
/// time, with `ChunkFrames`.
actor FrameImageProvider {
    private let location: LibraryLocation
    /// Assets of recently used chunks, most recent last. Keeping them avoids reparsing
    /// the movie header for every frame while scrubbing within a chunk. An asset holds its
    /// file open, so they are kept only while frames are being asked for.
    private var assets: [(path: String, asset: AVURLAsset)] = []
    private static let maximumAssetCount = 6
    /// How long after the last frame asked for the assets are let go.
    static let idleInterval: Duration = .seconds(10)
    /// What `idleInterval` is measured on.
    private let clock: any Clock<Duration>
    private var release: Task<Void, Never>?

    init(location: LibraryLocation, clock: any Clock<Duration>) {
        self.location = location
        self.clock = clock
    }

    func image(for frame: FrameReference, requireExactSample: Bool = false) async throws -> CGImage {
        release?.cancel()
        defer {
            release = Task { [clock] in
                guard (try? await clock.sleep(for: Self.idleInterval)) != nil else { return }
                self.releaseAssets()
            }
        }
        let path = frame.chunkRelativePath
        let current = try asset(forChunkAt: path)
        do {
            return try await image(at: frame.chunkIndex, in: current, requireExactSample: requireExactSample)
        } catch {
            // An asset knows only the frames its file held when it was first read, and the
            // chunk being recorded has grown since. Read the file again.
            assets.removeAll { $0.path == path }
            let asset = try asset(forChunkAt: path)
            if requireExactSample {
                return try await image(at: frame.chunkIndex, in: asset, requireExactSample: true)
            }
            // The newest few frames are in the library before their movie fragment reaches
            // the disk. Until it does, the last frame that can be read stands in for them.
            let duration = try await asset.load(.duration)
            let readableCount = Int((duration.seconds * Double(ChunkRecord.frameRate)).rounded())
            guard readableCount > 0 else { throw error }
            if frame.chunkIndex >= readableCount { assets.removeAll { $0.path == path } }
            return try await image(at: min(frame.chunkIndex, readableCount - 1), in: asset, requireExactSample: false)
        }
    }

    private func releaseAssets() {
        assets.removeAll()
    }

    private func image(at index: Int, in asset: AVURLAsset, requireExactSample: Bool) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        // Every stored frame is a distinct moment, so the exact frame is required.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(value: CMTimeValue(index), timescale: ChunkRecord.frameRate)
        let result = try await generator.image(at: time)
        if requireExactSample && !Self.matches(result.actualTime, requested: time) {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result.image
    }

    nonisolated static func matches(_ actual: CMTime, requested: CMTime) -> Bool {
        actual.isNumeric && CMTimeCompare(actual, requested) == 0
    }

    private func asset(forChunkAt relativePath: String) throws -> AVURLAsset {
        if let index = assets.firstIndex(where: { $0.path == relativePath }) {
            let entry = assets.remove(at: index)
            assets.append(entry)
            return entry.asset
        }
        let url = location.chunkURL(relativePath: relativePath)
        // No fragment has reached disk yet. A later request can try again.
        guard try ChunkRecord.byteCount(at: url) > 0 else { throw CocoaError(.fileReadUnknown) }
        let asset = AVURLAsset(url: url)
        assets.append((relativePath, asset))
        if assets.count > Self.maximumAssetCount { assets.removeFirst() }
        return asset
    }
}
