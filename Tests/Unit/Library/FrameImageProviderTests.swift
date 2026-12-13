import AVFoundation
import Testing
@testable import App

@Suite(.temporaryFolder) struct FrameImageProviderTests {
    @Test(.timeLimit(.minutes(1))) func anEmptyMovieCanBeReadOnceItsFirstFrameArrives() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current)
        let url = location.chunkURL(relativePath: "chunk.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        let provider = FrameImageProvider(location: location, clock: TestClock())
        let frame = FrameReference(
            id: 1, date: Date(), chunkRelativePath: "chunk.mov", chunkIndex: 0,
            bundleID: "", appName: "", windowTitle: nil, url: nil
        )
        await #expect(throws: CocoaError(.fileReadUnknown)) { _ = try await provider.image(for: frame) }
        try FileManager.default.removeItem(at: url)
        let writer = try await ChunkWriter(url: url, width: 640, height: 360)
        _ = try await writer.append(TestImages.pixelBuffer(lines: ["First"], width: 640, height: 360))
        _ = try await writer.finish()
        #expect(try await provider.image(for: frame).width == 640)
    }

    /// A preview can stand in while a file grows. A selected picture and the
    /// commands which use it must wait for their own sample, including after a retry.
    @Test(.timeLimit(.minutes(1))) func anExactPictureCannotUseTheLastReadableSample() async throws {
        let requested = CMTime(value: 1, timescale: 30)
        #expect(FrameImageProvider.matches(CMTime(value: 20, timescale: 600), requested: requested))
        let otherTimes: [CMTime] = [
            .invalid, .indefinite, .positiveInfinity, .negativeInfinity, .zero,
            CMTime(value: 19, timescale: 600), CMTime(value: 21, timescale: 600),
            CMTime(value: 1, timescale: 30, flags: .valid, epoch: 1)
        ]
        for time in otherTimes { #expect(!FrameImageProvider.matches(time, requested: requested)) }

        let location = LibraryLocation(directory: TemporaryFolder.current)
        let path = "short.mov"
        let url = location.chunkURL(relativePath: path)
        func write(_ count: Int) async throws {
            let writer = try await ChunkWriter(url: url, width: 640, height: 360)
            for i in 0..<count {
                _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(i)"], width: 640, height: 360))
            }
            _ = try await writer.finish()
        }
        let provider = FrameImageProvider(location: location, clock: TestClock())
        let second = FrameReference(
            id: 2, date: Date(timeIntervalSince1970: 1_800_000_000), chunkRelativePath: path, chunkIndex: 1,
            bundleID: "", appName: "", windowTitle: nil, url: nil
        )
        try await write(1)
        #expect(try await provider.image(for: second).width == 640)
        await #expect(throws: (any Error).self) { _ = try await provider.image(for: second, requireExactSample: true) }
        #expect(try await provider.image(for: second).width == 640)
        let first = FrameReference(
            id: 1, date: second.date - 1, chunkRelativePath: path, chunkIndex: 0,
            bundleID: "", appName: "", windowTitle: nil, url: nil
        )
        // Keep the short version cached. An exact retry must reopen the file.
        #expect(try await provider.image(for: first, requireExactSample: true).width == 640)
        try FileManager.default.removeItem(at: url)
        try await write(2)
        #expect(try await provider.image(for: second, requireExactSample: true).width == 640)
    }

    /// The chunk being recorded grows after the timeline first reads it, and its newest
    /// frames are what a user scrolling back a little from "Now" asks for.
    @Test(.timeLimit(.minutes(1))) func framesAddedAfterAChunkWasFirstReadAreShown() async throws {
        let directory = TemporaryFolder.current.appending(path: "FrameImageProviderTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let path = "chunk.mov"
        let url = location.chunkURL(relativePath: path)
        let writer = try await ChunkWriter(url: url, width: 1920, height: 1080)
        let provider = FrameImageProvider(location: location, clock: TestClock())
        func frame(_ index: Int) -> FrameReference {
            FrameReference(
                id: Int64(index), date: Date(), chunkRelativePath: path, chunkIndex: index,
                bundleID: "", appName: "", windowTitle: nil, url: nil
            )
        }
        /// Appends frames, and waits until the file on disk holds at least `count` of them:
        /// the encoder and the file writer work in the background, a fragment at a time.
        func append(_ range: Range<Int>, untilOnDisk count: Int) async throws {
            for index in range { _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(index)"])) }
            while true {
                let duration = (try? await AVURLAsset(url: url).load(.duration)) ?? .zero
                if duration.isNumeric, Int((duration.seconds * Double(ChunkRecord.frameRate)).rounded()) >= count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        try await append(0..<12, untilOnDisk: 1)
        _ = try await provider.image(for: frame(0))
        try await append(12..<40, untilOnDisk: 31)
        // Frame 30 has reached the disk since the chunk was first read.
        _ = try await provider.image(for: frame(30))
        // Frame 39 may not have: the frame before it stands in until it does.
        _ = try await provider.image(for: frame(39))

        _ = try await writer.finish()
        _ = try await provider.image(for: frame(39))
    }

    /// What shows frames is closed most of the time, and a chunk's file is not held open for it.
    @Test(.timeLimit(.minutes(1))) func aChunkIsNotHeldOpenOnceNoFrameIsAskedFor() async throws {
        let directory = TemporaryFolder.current.appending(path: "FrameImageProviderTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let url = location.chunkURL(relativePath: "chunk.mov")
        do {
            let writer = try await ChunkWriter(url: url, width: 640, height: 360)
            for index in 0..<6 { _ = try await writer.append(TestImages.pixelBuffer(lines: ["Frame \(index)"])) }
            _ = try await writer.finish()
        }
        /// Whether this process has the chunk's file open.
        func isOpen() -> Bool {
            let path = url.resolvingSymlinksInPath().path
            return (0..<getdtablesize()).contains { descriptor in
                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return false }
                let open = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                return URL(fileURLWithPath: open).resolvingSymlinksInPath().path == path
            }
        }
        let clock = TestClock()
        let provider = FrameImageProvider(location: location, clock: clock)
        let frame = FrameReference(
            id: 1, date: Date(), chunkRelativePath: "chunk.mov", chunkIndex: 2, bundleID: "", appName: "", windowTitle: nil, url: nil
        )
        // The writer's own hold on the file ends some time after it finishes; the test's time
        // limit ends a wait for a hold that never ends.
        while isOpen() { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await provider.image(for: frame)
        // Held while frames are asked for, however long reading took.
        #expect(isOpen())
        // The file is closed some time after the provider lets its asset go.
        await clock.advance(by: FrameImageProvider.idleInterval)
        while isOpen() { try await Task.sleep(for: .milliseconds(10)) }
    }
}
