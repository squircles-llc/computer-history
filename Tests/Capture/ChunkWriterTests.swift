import CoreVideo
import Foundation
import IOSurface
import Testing
@testable import App

@Suite(.temporaryFolder) struct ChunkWriterTests {
    /// Captured frames are surfaces of the capture stream, which has only a few and stops
    /// delivering when none is free. So the writer must let go of earlier frames without
    /// waiting for later ones.
    @Test(.timeLimit(.minutes(1))) func earlierFramesAreReleasedWithoutWaitingForLaterOnes() async throws {
        let url = TemporaryFolder.current.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
        let writer = try await ChunkWriter(url: url, width: 5120, height: 2880)
        var surfaces: [IOSurfaceRef] = []
        for index in 0..<4 {
            // The capture stream's own format, on a surface, as its frames are.
            var created: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
            CVPixelBufferCreate(nil, 5120, 2880, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &created)
            // Nothing else writes to the buffer once it is handed over.
            nonisolated(unsafe) let pixelBuffer = try #require(created)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            memset(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0), Int32(60 + index * 40), CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) * 2880)
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            surfaces.append(try #require(CVPixelBufferGetIOSurface(pixelBuffer)).takeUnretainedValue())
            _ = try await writer.append(CVReadOnlyPixelBuffer(unsafeBuffer: pixelBuffer))
        }
        // The encoder works in the background and takes as long as the Mac is busy. A writer
        // that waited for later frames would hold the earlier ones however long this waits,
        // and the test's time limit would end it.
        while surfaces.count(where: { IOSurfaceIsInUse($0) }) > 1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = try await writer.finish()
    }

    /// The encoder gives frames later than they are handed over, as late as the Mac is busy;
    /// each goes to the file once it is given, without waiting for a later frame or the end.
    @Test(.timeLimit(.minutes(1))) func encodedFramesReachTheFileWithoutALaterCall() async throws {
        let url = TemporaryFolder.current.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
        let writer = try await ChunkWriter(url: url, width: 1920, height: 1080)
        for index in 0..<12 { _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(index)"])) }
        // The movie's fragments hold 5 frames each; the last frames wait for the next fragment.
        while await ChunkRecovery.measure(url).frameCount < 10 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await writer.finish() > 0)
        #expect(await ChunkRecovery.measure(url).frameCount == 12)
    }
}
