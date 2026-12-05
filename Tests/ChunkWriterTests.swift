import CoreVideo
import Foundation
import IOSurface
import Testing
@testable import App

@Suite struct ChunkWriterTests {
    /// Captured frames are surfaces of the capture stream, which has only a few and stops
    /// delivering when none is free. So the writer must let go of earlier frames without
    /// waiting for later ones.
    @Test func earlierFramesAreReleasedWithoutWaitingForLaterOnes() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try ChunkWriter(url: url, width: 5120, height: 2880)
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
        // The encoder works in the background; give it time to finish what it can.
        try await Task.sleep(for: .seconds(2))
        let heldCount = surfaces.count(where: { IOSurfaceIsInUse($0) })
        _ = await writer.finish()
        #expect(heldCount <= 1)
    }
}
