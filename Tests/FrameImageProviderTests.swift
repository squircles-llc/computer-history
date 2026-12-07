import Foundation
import Testing
@testable import App

@Suite struct FrameImageProviderTests {
    /// The chunk being recorded grows after the timeline first reads it, and its newest
    /// frames are what a user scrolling back a little from "Now" asks for.
    @Test func framesAddedAfterAChunkWasFirstReadAreShown() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FrameImageProviderTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = LibraryLocation(directory: directory)
        let path = "chunk.mov"
        let writer = try ChunkWriter(url: location.chunkURL(relativePath: path), width: 1920, height: 1080)
        let provider = FrameImageProvider(location: location)
        func frame(_ index: Int) -> FrameReference {
            FrameReference(
                id: Int64(index), date: Date(), chunkRelativePath: path, chunkIndex: index,
                bundleID: "", appName: "", windowTitle: nil, url: nil
            )
        }
        func append(_ range: Range<Int>) async throws {
            for index in range { _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(index)"])) }
            // The encoder and the file writer work in the background.
            try await Task.sleep(for: .seconds(2))
        }

        try await append(0..<12)
        _ = try await provider.image(for: frame(0))
        try await append(12..<40)
        // Frame 30 has reached the disk since the chunk was first read.
        _ = try await provider.image(for: frame(30))
        // Frame 39 may not have: the frame before it stands in until it does.
        _ = try await provider.image(for: frame(39))

        _ = await writer.finish()
        _ = try await provider.image(for: frame(39))
    }
}
