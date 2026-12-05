import AVFoundation
import CoreGraphics

/// Decodes the image of a recorded frame from its chunk.
actor FrameImageProvider {
    private let location: LibraryLocation
    /// Assets of recently used chunks, most recent last. Keeping them avoids reparsing
    /// the movie header for every frame while scrubbing within a chunk.
    private var assets: [(path: String, asset: AVURLAsset)] = []
    private static let maximumAssetCount = 6

    init(location: LibraryLocation) {
        self.location = location
    }

    func image(for frame: FrameReference) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset(forChunkAt: frame.chunkRelativePath))
        // Every stored frame is a distinct moment, so the exact frame is required.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(value: CMTimeValue(frame.chunkIndex), timescale: ChunkRecord.frameRate)
        return try await generator.image(at: time).image
    }

    private func asset(forChunkAt relativePath: String) -> AVURLAsset {
        if let index = assets.firstIndex(where: { $0.path == relativePath }) {
            let entry = assets.remove(at: index)
            assets.append(entry)
            return entry.asset
        }
        let asset = AVURLAsset(url: location.chunkURL(relativePath: relativePath))
        assets.append((relativePath, asset))
        if assets.count > Self.maximumAssetCount { assets.removeFirst() }
        return asset
    }
}
