import CoreVideo
import Foundation
import Testing
@testable import App

@Suite(.temporaryFolder) struct ChunkFramesTests {
    /// The frames asked for come in the order the chunk holds them, captured size and pixel
    /// format; those the file does not hold are named once the file has no more.
    @Test(.timeLimit(.minutes(1))) func theFramesAskedForComeInOrder() async throws {
        let url = TemporaryFolder.current.appending(path: "ChunkFramesTests-\(UUID().uuidString)/chunk.mov")
        let writer = try await ChunkWriter(url: url, width: 640, height: 360)
        for index in 0..<40 { _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(index)"], width: 640, height: 360)) }
        _ = try await writer.finish()

        let frames = try await ChunkFrames([2, 5, 31, 39, 40, 52], ofChunkAt: url)
        var given: [Int] = []
        while let frame = try await frames.next() {
            given.append(frame.index)
            let (width, height, format) = frame.pixelBuffer.withUnsafeBuffer {
                (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0), CVPixelBufferGetPixelFormatType($0))
            }
            #expect(width == 640 && height == 360 && format == kCVPixelFormatType_32BGRA)
        }
        #expect(given == [2, 5, 31, 39])
        #expect(frames.missing == [40, 52])
    }

    @Test(.timeLimit(.minutes(1))) func anEmptyFileHoldsNoneOfTheRequestedFrames() async throws {
        let url = TemporaryFolder.current.appending(path: "Empty-\(UUID().uuidString).mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        let frames = try await ChunkFrames([0, 4], ofChunkAt: url)
        #expect(try await frames.next() == nil)
        #expect(frames.missing == [0, 4])
        let measured = try await ChunkRecovery.measure(url)
        #expect(measured.frameCount == 0 && measured.byteCount == 0)
    }

    /// A file that is not a movie cannot be read: nothing is given.
    @Test(.timeLimit(.minutes(1))) func aFileThatIsNotAMovieIsNotRead() async throws {
        let url = TemporaryFolder.current.appending(path: "ChunkFramesTests-\(UUID().uuidString)/chunk.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a movie".utf8).write(to: url)
        await #expect(throws: (any Error).self) { _ = try await ChunkFrames([0], ofChunkAt: url) }
    }
}
