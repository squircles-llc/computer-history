import AVFoundation
import CoreVideo
import Foundation
import IOSurface
import Testing
import VideoToolbox
@testable import App

@Suite(.temporaryFolder) struct ChunkWriterTests {
    enum FailureAt: CaseIterable {
        case submission, callbackDuringSubmission, callbackAfterSubmission, droppedFrame
        case callbackDuringNextRejection, callbackDuringNextAcceptance

        var submitted: Int {
            switch self {
            case .submission: 3
            case .callbackDuringNextAcceptance: 5
            default: 4
            }
        }
    }

    /// Hold the first file write. A later failure must stop submissions before that write
    /// resumes, while every good frame ahead of the failure still belongs in the movie.
    @Test(.timeLimit(.minutes(1)), arguments: FailureAt.allCases)
    func encodingFailureStopsSubmissionsWhileEarlierFramesDrain(_ failureAt: FailureAt) async throws {
        let url = TemporaryFolder.current.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
        let gate = TestSuspension()
        defer { gate.release() }
        let writer = try await ChunkWriter(url: url, width: 640, height: 360) { receiver, frame in
            await gate.suspendOnce()
            try await receiver.append(frame)
        }
        for index in 0..<3 {
            let frame = TestImages.pixelBuffer(lines: ["Frame \(index)"], width: 640, height: 360)
            #expect(try await writer.append(frame) == index)
        }
        let status: OSStatus = failureAt == .droppedFrame ? kVTVideoEncoderMalfunctionErr : kVTVideoEncoderNotAvailableNowErr
        let failure = ChunkWriter.Failure.encoding(status)
        // Set by one call of the writer and read after it.
        nonisolated(unsafe) var later: VTCompressionOutputHandler?
        do {
            let index = try await writer.append { session, time, duration, output in
                #expect(time == CMTime(value: 3, timescale: ChunkRecord.frameRate))
                #expect(duration == CMTime(value: 1, timescale: ChunkRecord.frameRate))
                // A rejection can precede callbacks. A callback must follow the earlier ones.
                if failureAt == .submission { return status }
                #expect(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr)
                if failureAt == .droppedFrame {
                    output(noErr, .frameDropped, nil)
                } else if failureAt == .callbackDuringSubmission {
                    output(status, [], nil)
                } else {
                    later = output
                }
                return noErr
            }
            #expect(index == 3)
            let report = try #require(later)
            if failureAt == .callbackAfterSubmission {
                report(status, [], nil)
            } else {
                // The next call is in flight when the previous frame fails. Neither a
                // second error nor a successful callback may change the result.
                let next = TestImages.pixelBuffer(lines: ["Later"], width: 640, height: 360)
                await #expect(throws: failure) {
                    _ = try await writer.append { session, time, duration, output in
                        report(status, [], nil)
                        if failureAt == .callbackDuringNextRejection { return kVTInvalidSessionErr }
                        return next.withUnsafeBuffer { buffer in
                            VTCompressionSessionEncodeFrame(
                                session, imageBuffer: buffer, presentationTimeStamp: time, duration: duration, frameProperties: nil,
                                infoFlagsOut: nil, outputHandler: output
                            )
                        }
                    }
                }
            }
        } catch let error as ChunkWriter.Failure {
            #expect(later == nil)
            #expect(error == failure)
        }
        #expect(writer.frameCount == failureAt.submitted)
        await #expect(throws: failure) {
            _ = try await writer.append { _, _, _, _ in
                Issue.record("A frame reached the encoder after a failure")
                return kVTInvalidSessionErr
            }
        }
        #expect(writer.frameCount == failureAt.submitted)
        gate.release()
        await #expect(throws: failure) { _ = try await writer.finish() }
        try await checkFirstThreeFrames(at: url)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func anAcceptedFrameWithNoOutputCannotBeCountedAsStored(hasFirst: Bool, followedByAnotherFrame: Bool) async throws {
        let url = TemporaryFolder.current.appending(path: "NoOutput-\(UUID().uuidString).mov")
        let writer = try await ChunkWriter(url: url, width: 640, height: 360)
        if hasFirst { _ = try await writer.append(TestImages.pixelBuffer(lines: ["First"], width: 640, height: 360)) }
        _ = try await writer.append { _, _, _, _ in noErr }
        let failure = ChunkWriter.Failure.encoding(kVTVideoEncoderMalfunctionErr)
        if followedByAnotherFrame {
            do {
                _ = try await writer.append(TestImages.pixelBuffer(lines: ["Third"], width: 640, height: 360))
            } catch {
                #expect(error as? ChunkWriter.Failure == failure)
            }
        }
        await #expect(throws: failure) { _ = try await writer.finish() }
        #expect(try await ChunkRecovery.measure(url).frameCount == (hasFirst ? 1 : 0))
    }

    @Test(.timeLimit(.minutes(1))) func aFailedWriteEndsTheMovieBeforeTheFailedFrame() async throws {
        let url = TemporaryFolder.current.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
        let gate = TestSuspension()
        defer { gate.release() }
        let writer = try await ChunkWriter(url: url, width: 640, height: 360) { receiver, frame in
            await gate.suspendOnce()
            if frame.presentationTimeStamp == CMTime(value: 3, timescale: ChunkRecord.frameRate) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try await receiver.append(frame)
        }
        for index in 0..<5 {
            _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(index)"], width: 640, height: 360))
        }
        gate.release()
        await #expect(throws: CocoaError(.fileWriteOutOfSpace)) { _ = try await writer.finish() }
        try await checkFirstThreeFrames(at: url)
    }

    private func checkFirstThreeFrames(at url: URL) async throws {
        #expect(try await ChunkRecovery.measure(url).frameCount == 3)
        let frames = try await ChunkFrames([0, 1, 2, 3, 4], ofChunkAt: url)
        var indexes: [Int] = []
        while let frame = try await frames.next() { indexes.append(frame.index) }
        #expect(indexes == [0, 1, 2])
        #expect(frames.missing == [3, 4])
    }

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
        while try await ChunkRecovery.measure(url).frameCount < 10 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await writer.finish() > 0)
        #expect(try await ChunkRecovery.measure(url).frameCount == 12)
    }
    /// A movie holds no frame only if its file shows it: it is missing or empty, or it ends
    /// before the movie's header.
    @Test func aLengthOfZeroIsNotTakenForAnEmptyMovie() async throws {
        let missing = TemporaryFolder.current.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
        #expect(try await ChunkRecovery.measure(missing).frameCount == 0)
        try FileManager.default.createDirectory(at: TemporaryFolder.current, withIntermediateDirectories: true)
        func measure(_ data: Data) async throws -> Int {
            // The system can keep what it read of a file by its name.
            let url = TemporaryFolder.current.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
            try data.write(to: url)
            return try await ChunkRecovery.measure(url).frameCount
        }
        func box(_ type: String, _ content: Data, length: Int? = nil) -> Data {
            withUnsafeBytes(of: UInt32(length ?? content.count + 8).bigEndian) { Data($0) } + Data(type.utf8) + content
        }
        #expect(try await measure(Data()) == 0)
        #expect(try await measure(box("ftyp", Data("qt  ".utf8)) + box("mdat", Data(count: 100), length: 5_000)) == 0)
        await #expect(throws: (any Error).self) { try await measure(box("ftyp", Data("qt  ".utf8)) + box("mdat", Data(count: 100), length: 3)) }

        // A whole movie whose header counts time so fast that its length rounds to no frame.
        let movie = TemporaryFolder.current.appending(path: "ChunkWriterTests-\(UUID().uuidString).mov")
        let writer = try await ChunkWriter(url: movie, width: 640, height: 360)
        _ = try await writer.append(TestImages.pixelBuffer(lines: ["One"], width: 640, height: 360))
        _ = try await writer.finish()
        var data = try Data(contentsOf: movie)
        #expect(try await measure(data) == 1)
        for type in ["mvhd", "mdhd"] {
            // The header made with the first frame is still there, as part of the content.
            let found = try #require(data.range(of: Data(type.utf8), options: .backwards))
            data.replaceSubrange(found.lowerBound + 16..<found.lowerBound + 20, with: Data([0x7F, 0xFF, 0xFF, 0xFF]))
        }
        await #expect(throws: ChunkRecovery.Failure.self) { try await measure(data) }
    }
}
