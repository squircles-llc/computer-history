import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import App

/// What recording does when a video encoder stops answering. The encoder that is stuck is a
/// stand-in (`TestEncoders`).
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct VideoEncodersTests {
    private func url() -> URL { TemporaryFolder.current.appending(path: "VideoEncodersTests-\(UUID().uuidString).mov") }

    /// A picture of one gray, which a frame is told by.
    private func gray(_ level: Int) throws -> CVReadOnlyPixelBuffer {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &created)
        // Nothing else writes to the buffer once it is handed over.
        nonisolated(unsafe) let buffer = try #require(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        for (plane, value) in [(0, level), (1, 128)] {
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), Int32(value), CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return CVReadOnlyPixelBuffer(unsafeBuffer: buffer)
    }

    /// Waits until the hardware has left a call unanswered for longer than the limit.
    private func giveUpOnTheHardware(_ test: TestEncoders) async throws {
        test.stop(.hardware)
        let url = url()
        let attempt = Task { _ = try await ChunkWriter(url: url, width: 640, height: 360, encoders: test.encoders) }
        try await test.giveUp()
        await #expect(throws: VideoEncoders.NotAnswering.self) { try await attempt.value }
        #expect(try test.encoders.available() == .software)
    }

    /// The encoder takes no more frames, or takes one and does not give it back: the movie ends
    /// with the frames before. Finishing a movie does not depend on the encoder.
    @Test(arguments: [nil, false, true]) func anEncoderThatStopsAnsweringEndsTheMovie(afterTakingAFrame: Bool?) async throws {
        let test = TestEncoders()
        defer { test.letGoOn() }
        let url = url()
        let writer = try await ChunkWriter(url: url, width: 640, height: 360, encoders: test.encoders)
        for index in 0..<4 { #expect(try await writer.append(gray(60 + 40 * index)) == index) }
        while try await ChunkRecovery.measure(url).frameCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        if let afterTakingAFrame {
            let frame = try gray(220)
            if !afterTakingAFrame { test.stop(.hardware) }
            let limit = Task { try await test.giveUp() }
            await #expect(throws: VideoEncoders.NotAnswering.self) {
                _ = try await writer.append { session, time, duration, output in
                    if afterTakingAFrame {
                        test.stop(.hardware)
                        return noErr
                    }
                    return frame.withUnsafeBuffer { buffer in
                        VTCompressionSessionEncodeFrame(
                            session, imageBuffer: buffer, presentationTimeStamp: time, duration: duration, frameProperties: nil, infoFlagsOut: nil,
                            outputHandler: output
                        )
                    }
                }
            }
            try await limit.value
            #expect(writer.watch.hasFailed)
            let calls = test.callCount(.hardware)
            // The encoder is still stuck: finishing must not ask it again.
            await #expect(throws: VideoEncoders.NotAnswering.self) { _ = try await writer.finish() }
            #expect(test.callCount(.hardware) == calls)
        } else {
            test.stop(.hardware)
            #expect(try await writer.finish() > 0)
        }
        #expect(try await ChunkRecovery.measure(url).frameCount == 4)
        try await expectGrays((0..<4).map { 60 + 40 * $0 }, in: url)
        guard afterTakingAFrame != nil else { return }
        // The hardware is used again once it has answered.
        #expect(try test.encoders.available() == .software)
        test.letGoOn()
        while (try? test.encoders.available()) != .hardware { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// Each time the hardware stops costs the limit. After the second it is left alone, even
    /// once it answers; two displays that wait for it together count once.
    @Test func hardwareThatStopsTwiceIsNotUsedAgain() async throws {
        let test = TestEncoders()
        defer { test.letGoOn() }
        for stop in 1...2 {
            test.stop(.hardware)
            let attempts = [url(), url()].map { url in Task { _ = try await ChunkWriter(url: url, width: 640, height: 360, encoders: test.encoders) } }
            try await test.giveUp(onCall: 2)
            for attempt in attempts { await #expect(throws: VideoEncoders.NotAnswering.self) { try await attempt.value } }
            #expect(try test.encoders.available() == .software)
            test.letGoOn()
            if stop == 1 { while try test.encoders.available() != .hardware { try await Task.sleep(for: .milliseconds(5)) } }
        }
        // Long enough for the calls let go on to come back.
        try await Task.sleep(for: .milliseconds(300))
        #expect(try test.encoders.available() == .software)
        let calls = test.callCount(.hardware)
        let writer = try await ChunkWriter(url: url(), width: 640, height: 360, encoders: test.encoders)
        #expect(try await writer.append(gray(60)) == 0)
        _ = try await writer.finish()
        #expect(test.callCount(.hardware) == calls)
    }

    /// The processor's movies are like the hardware's: every frame is there in its place. A
    /// movie written again can hold frames of both: those copied as they are, and new ones.
    @Test(arguments: [false, true]) func theProcessorGoesOnWithMovies(afterCopiedFrames: Bool) async throws {
        let test = TestEncoders()
        defer { test.letGoOn() }
        let source = url()
        if afterCopiedFrames {
            let writer = try await ChunkWriter(url: source, width: 640, height: 360, encoders: test.encoders)
            for index in 0..<3 { _ = try await writer.append(gray(60 + 30 * index)) }
            _ = try await writer.finish()
        }
        try await giveUpOnTheHardware(test)
        let url = url()
        let writer = try await ChunkWriter(url: url, width: 640, height: 360, encoders: test.encoders)
        if afterCopiedFrames {
            let asset = AVURLAsset(url: source)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let samples = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
            try reader.start()
            while let sample = try await samples.next() {
                guard sample.withUnsafeSampleBuffer({ CMSampleBufferGetNumSamples($0) }) > 0 else { continue }
                _ = try writer.append(copying: sample)
            }
            #expect(writer.frameCount == 3)
        } else {
            for index in 0..<3 { _ = try await writer.append(gray(60 + 30 * index)) }
        }
        for index in 3..<6 { #expect(try await writer.append(gray(60 + 30 * index)) == index) }
        #expect(try await writer.finish() > 0)
        #expect(try await ChunkRecovery.measure(url).frameCount == 6)
        try await expectGrays((0..<6).map { 60 + 30 * $0 }, in: url)
    }

    /// The encoder stops while the screen is recorded. What is captured after it is given up on
    /// is stored by the processor's encoder; with that one stuck too, the state says that
    /// nothing is stored until one answers.
    @Test(arguments: [false, true]) func recordingGoesOnOrSaysThatItCannot(everyEncoderIsStuck: Bool) async throws {
        let test = TestEncoders()
        defer { test.letGoOn() }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")), commitInterval: nil)
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(
            library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock, encoders: test.encoders
        ) { _, _ in Task { .observed(nil) } }
        func capture(_ level: Int) throws -> CaptureSample {
            let sample = CaptureSample(pixelBuffer: try gray(level), displayID: 1, date: Date())
            pipeline.submit(sample)
            return sample
        }
        _ = try capture(60)
        while try await library.identifierSeeds().frame == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await library.commit()
        #expect(pipeline.storage == .storing)

        test.stop(.hardware)
        let lost = try capture(90)
        try await test.giveUp()
        while pipeline.storage == .storing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pipeline.storage == .notStoring(nil))
        // The display's image is taken again, changed or not.
        while !lost.outcome.didFail { try await Task.sleep(for: .milliseconds(5)) }
        // The failed movie's end and the lost image are two losses. An image captured between
        // them is taken again too, so the next one here comes after both.
        await pipeline.seal()

        if everyEncoderIsStuck {
            test.stop(.software)
            let second = try capture(120)
            try await test.giveUp(onCall: 2)
            while !second.outcome.didFail { try await Task.sleep(for: .milliseconds(5)) }
            let calls = (test.callCount(.hardware), test.callCount(.software))
            // No limit is waited for again: with no encoder left, a frame fails at once.
            let third = try capture(150)
            await pipeline.seal()
            #expect(third.outcome.didFail)
            #expect(pipeline.storage == .notStoring(nil))
            #expect((test.callCount(.hardware), test.callCount(.software)) == calls)
            test.letGoOn()
            while (try? test.encoders.available()) != .hardware { try await Task.sleep(for: .milliseconds(5)) }
        }
        let after = try capture(180)
        await pipeline.seal()
        try await library.commit()
        #expect(!after.outcome.didFail)
        #expect(pipeline.storage == .storing)
        #expect(try library.unsealedChunks().isEmpty)
        #expect(try await library.identifierSeeds().frame >= 2)
        await indexer.drain()
        try await library.close()
    }

    /// The encoder stops at an image of one display. The movie of the other, open on the same
    /// encoder, loses nothing: it is finished whole, and its next image goes to a new one.
    @Test func theOtherDisplaysMovieIsFinishedWhole() async throws {
        let test = TestEncoders()
        defer { test.letGoOn() }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")), commitInterval: nil)
        let clock = TestClock()
        let indexer = TextIndexer(library: library, clock: clock, reader: TestReader())
        let pipeline = CapturePipeline(
            library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock, encoders: test.encoders
        ) { _, _ in Task { .observed(nil) } }
        func capture(_ level: Int, of display: CGDirectDisplayID) throws -> CaptureSample {
            let sample = CaptureSample(pixelBuffer: try gray(level), displayID: display, date: Date())
            pipeline.submit(sample)
            return sample
        }
        _ = try capture(60, of: 1)
        _ = try capture(90, of: 2)
        while try await library.identifierSeeds().frame < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try await library.commit()

        test.stop(.hardware)
        let lost = try capture(120, of: 1)
        try await test.giveUp()
        // Both reports of the loss are made in the turn that gives up, so the next comes after.
        try await wait(until: "the image is lost") { lost.outcome.didFail }
        await pipeline.sealChunks(except: [1, 2])
        let calls = test.callCount(.hardware)
        let next = try capture(150, of: 2)
        await pipeline.sealChunks(except: [1, 2])
        try await library.commit()
        #expect(!next.outcome.didFail)
        #expect(pipeline.storage == .storing)
        #expect(test.callCount(.hardware) == calls)
        // The first movie is finished, and not only as far as it had reached the disk. Only the
        // new one is open.
        #expect(try library.unsealedChunks().count == 1)
        await pipeline.seal()
        #expect(try library.unsealedChunks().isEmpty)
        let first = try #require(try await library.frame(id: 2)), second = try #require(try await library.frame(id: 3))
        #expect((first.displayID, second.displayID) == (2, 2))
        #expect(first.chunkRelativePath != second.chunkRelativePath)
        try await expectGrays([90], in: library.location.chunkURL(relativePath: first.chunkRelativePath))
        await indexer.drain()
        try await library.close()
    }

    /// Two displays are recorded. The movie of the second is open on the encoder that is stuck
    /// with the first: nobody waits for the encoder twice.
    @Test func aStuckEncoderIsWaitedForOnce() async throws {
        try await Task(priority: .userInitiated) {
            let test = TestEncoders()
            defer { test.letGoOn() }
            let first = try await ChunkWriter(url: url(), width: 640, height: 360, encoders: test.encoders)
            let second = try await ChunkWriter(url: url(), width: 640, height: 360, encoders: test.encoders)
            test.stop(.hardware)
            // Someone waits for it, as when the timeline opens: the shorter limit holds.
            let limit = Task { try await test.giveUp(after: VideoEncoders.awaitedLimit) }
            let frame = try gray(60)
            await #expect(throws: VideoEncoders.NotAnswering.self) { _ = try await first.append(frame) }
            try await limit.value
            let calls = test.callCount(.hardware)
            await #expect(throws: VideoEncoders.NotAnswering.self) { _ = try await second.append(frame) }
            await #expect(throws: VideoEncoders.NotAnswering.self) { _ = try await second.finish() }
            #expect(test.callCount(.hardware) == calls)
        }.value
    }

    /// Checks the gray of each frame of a movie.
    private func expectGrays(_ expected: [Int], in url: URL) async throws {
        let frames = try await ChunkFrames(Array(expected.indices), ofChunkAt: url)
        var found: [Int] = []
        while let frame = try await frames.next() {
            let green = frame.pixelBuffer.withUnsafeBuffer { buffer in
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                let middle = CVPixelBufferGetBytesPerRow(buffer) * (CVPixelBufferGetHeight(buffer) / 2) + 4 * (CVPixelBufferGetWidth(buffer) / 2)
                return CVPixelBufferGetBaseAddress(buffer)!.load(fromByteOffset: middle + 1, as: UInt8.self)
            }
            // From full range back to video range.
            found.append(Int((Double(green) * 219 / 255 + 16).rounded()))
        }
        #expect(found.count == expected.count)
        for (found, expected) in zip(found, expected) { #expect(abs(found - expected) <= 6) }
    }
}
