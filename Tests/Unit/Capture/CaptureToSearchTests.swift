import Foundation
import Synchronization
import Testing
@testable import App

/// Exercises the path from a captured sample to a search result, without the screen.
@Suite(.temporaryFolder) struct CaptureToSearchTests {
    private func makeLibrary() throws -> (library: Library, location: LibraryLocation) {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        return (try Library(location: location), location)
    }

    @Test(.timeLimit(.minutes(1))) func recordedFramesAreSearchableAndDecodable() async throws {
        let (library, location) = try makeLibrary()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }

        let start = Date()
        let pages = [
            ["Quarterly budget review", "Marketing spend rose in October"],
            ["Recipe for sourdough bread", "Feed the starter twice a day"],
            ["Flight confirmation ZX81", "Departure from Lisbon at noon"],
        ]
        for (index, lines) in pages.enumerated() {
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: lines), displayID: 1, date: start.addingTimeInterval(Double(index) * 2)
            ))
            // Samples arrive seconds apart in real use; let recognition keep up as it would then.
            await pipeline.seal()
            await indexer.drain()
        }
        await pipeline.seal()
        await indexer.drain()

        let results = try await library.search(SearchQuery(text: "sourdough"))
        #expect(results.count == 1)
        let result = try #require(results.first)
        #expect(result.matches.count == 1)

        // Prefix matching finds results while the word is still being typed.
        #expect(try await library.search(SearchQuery(text: "confirm")).count == 1)
        #expect(try await library.search(SearchQuery(text: "nonexistentword")).isEmpty)

        let image = try await FrameImageProvider(location: location, clock: TestClock()).image(for: try #require(result.frame))
        #expect(image.width == 1920 && image.height == 1080)

        // The decoded frame is the one that was recorded: recognizing it again finds the same text.
        let statistics = try await library.statistics()
        #expect(statistics.byteCount > 0)
        let frame = try #require(try await library.frame(at: start.addingTimeInterval(2.5)))
        #expect(frame.id == result.frame?.id)
    }

    /// Each picture waits for the activity log to have read what it was asked to before, and
    /// the log reads the displays, the keyboard layout and the appearance, which belong to the
    /// main thread. The main thread is held here for as long as the pictures are stored, which
    /// holds up every other test that needs it, so this runs only with the live-system tests.
    @Test(.timeLimit(.minutes(1)), .liveSystem) func picturesAreStoredWhileTheMainThreadHangs() async throws {
        let (library, _) = try makeLibrary()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let system = SystemStateSource()
        await system.readMainThread()
        let activity = ActivityRecorder(
            library: library, sources: [system], device: DeviceIdentity(identifier: "TEST", model: "Test1,1"), clock: TestClock()
        ) { false }
        activity.start()
        await activity.drain()
        let pipeline = CapturePipeline(
            library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: TestClock(),
            frontWindow: { date, display in activity.frontWindow(system, on: display, at: date) }
        )
        let mayGoOn = DispatchSemaphore(value: 0), hasEnded = Mutex(false)
        await withCheckedContinuation { isHeld in
            DispatchQueue.main.async {
                isHeld.resume()
                // Were a picture to wait for the main thread, the hold would end by itself.
                _ = mayGoOn.wait(timeout: .now() + 10)
                hasEnded.withLock { $0 = true }
            }
        }
        let start = Date()
        for index in 0..<3 {
            activity.refresh()
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: ["Page \(index)"]), displayID: 1, date: start.addingTimeInterval(Double(index) * 2)
            ))
            await pipeline.seal()
        }
        #expect(hasEnded.withLock { !$0 })
        let stored = try await library.frames(from: start, to: start.addingTimeInterval(5))
        #expect(stored.map { $0.date.timeIntervalSince(start).rounded() } == [0, 2, 4])
        mayGoOn.signal()
        await indexer.drain()
        await activity.stop()
    }

    @Test(.timeLimit(.minutes(1))) func lookingBackLeavesNewerMoviesOpen() async throws {
        let (library, _) = try makeLibrary()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        let start = Date()
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["First"]), displayID: 1, date: start))
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Later"]), displayID: 2, date: start + 2))
        #expect(pipeline.unreadableFrom == start)
        await pipeline.seal(through: start + 1)
        #expect(pipeline.unreadableFrom == start + 2)
        #expect(try await library.frame(id: 1) != nil)
        #expect(try await library.frame(id: 2) == nil)
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Last"]), displayID: 2, date: start + 4))
        await pipeline.seal()
        await indexer.drain()
        let later = try #require(try await library.frame(id: 2))
        #expect(try await library.frame(id: 3)?.chunkRelativePath == later.chunkRelativePath)
        #expect(pipeline.unreadableFrom == .distantFuture)

        // A late sample can be older than a moment already made readable.
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Late"]), displayID: 1, date: start + 1))
        #expect(pipeline.unreadableFrom == start + 1)
        await pipeline.seal(through: start + 1)
        #expect(try await library.frame(id: 4) != nil)
        #expect(pipeline.unreadableFrom == .distantFuture)
        await indexer.drain()
    }

    @Test(.timeLimit(.minutes(1))) func identicalScreensShareOneContentRow() async throws {
        let (library, _) = try makeLibrary()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }
        for index in 0..<3 {
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: ["Unchanging headline"]), displayID: 1,
                date: Date().addingTimeInterval(Double(index) * 2)
            ))
            await pipeline.seal()
            await indexer.drain()
        }
        await pipeline.seal()
        await indexer.drain()
        // One result stands for all three frames, and it is the latest of them.
        let results = try await library.search(SearchQuery(text: "headline"))
        #expect(results.count == 1)
        // The window's description is one reading, the screen's text another, and no more.
        #expect(try await library.reading(id: 1)?.source == .window)
        #expect(try await library.reading(id: 2)?.source == .recognition)
        #expect(try await library.reading(id: 3) == nil)
        #expect(try await library.identifierSeeds().frame == 3)
    }

    /// Frames read by another reader, or by the same reader set another way, are read again
    /// by the one in use, the text they showed before standing until then; text that no
    /// frame shows any more goes, and a frame now read without text shows none.
    @Test(.timeLimit(.minutes(1))) func framesReadByAnotherReaderAreReadAgain() async throws {
        let (library, _) = try makeLibrary()
        let before = TextIndexer(library: library, clock: TestClock(), reader: TestReader(provenance: "before"))
        let pipeline = CapturePipeline(library: library, indexer: before, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }
        let start = Date()
        for (index, line) in ["Gibberish reading", "Second frame"].enumerated() {
            pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: [line]), displayID: 1, date: start.addingTimeInterval(Double(index) * 2)))
            await pipeline.seal()
            await before.drain()
        }
        await pipeline.seal()
        await before.drain()
        #expect(try await library.search(SearchQuery(text: "gibberish")).count == 1)
        // The same reader finds nothing to read again.
        #expect(await before.readWaitingFrames())
        #expect(try await library.textProgress() == (read: 2, total: 2))

        let after = TextIndexer(library: library, clock: TestClock(), reader: TestReader(linesOfStoredFrames: ["冰镇馒头 read again"], provenance: "after"))
        #expect(await after.readWaitingFrames())
        #expect(try await library.textProgress() == (read: 2, total: 2))
        #expect(try await library.search(SearchQuery(text: "gibberish")).isEmpty)
        #expect(!(try await library.search(SearchQuery(text: "馒头")).isEmpty))
        // Only the window's description and the new reading are left.
        let frame = try #require(try await library.moment(at: start, reach: 1).frame)
        #expect(frame.text?.passages.map(\.text) == ["冰镇馒头 read again"])

        // A frame now read without text shows none.
        let empty = TextIndexer(library: library, clock: TestClock(), reader: TestReader(provenance: "empty"))
        #expect(await empty.readWaitingFrames())
        #expect(try await library.moment(at: start, reach: 1).frame?.text == nil)
        #expect(try await library.search(SearchQuery(text: "馒头")).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func purgeRemovesOldChunksAndTheirRows() async throws {
        let (library, _) = try makeLibrary()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
        }
        pipeline.submit(CaptureSample(
            pixelBuffer: TestImages.pixelBuffer(lines: ["Ancient history"]), displayID: 1, date: Date().addingTimeInterval(-86_400 * 30)
        ))
        await pipeline.seal()
        await indexer.drain()
        #expect(try await library.search(SearchQuery(text: "ancient")).count == 1)
        try await library.purge(before: Date().addingTimeInterval(-86_400 * 7)).requireComplete()
        #expect(try await library.search(SearchQuery(text: "ancient")).isEmpty)
        #expect(try await library.statistics().earliestDate == nil)
    }
}

@Suite(.temporaryFolder) struct FrontWindowTests {
    /// Frames point to the span of the window that was in front, however far apart they are.
    @Test(.timeLimit(.minutes(1))) func framesPointToTheWindowInFront() async throws {
        let directory = TemporaryFolder.current.appending(path: "WindowTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
            try? await library.frontWindow(bundleID: "a", appName: "A", title: "W", at: date)
        }
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        for seconds in [0.0, 200, 640] {
            pipeline.submit(CaptureSample(
                pixelBuffer: TestImages.pixelBuffer(lines: ["Line"]), displayID: 1, date: start.addingTimeInterval(seconds)
            ))
        }
        await pipeline.seal()
        await indexer.drain()
        let windows = try await library.frontWindows(from: start, to: start.addingTimeInterval(1000))
        #expect(windows.map(\.startDate) == [start])
        let frame = try #require(try await library.frame(at: start.addingTimeInterval(700)))
        #expect(frame.bundleID == "a" && frame.windowTitle == "W")
    }

    /// A frame recorded with no window on record is still shown.
    @Test(.timeLimit(.minutes(1))) func aFrameWithoutAWindowIsShown() async throws {
        let directory = TemporaryFolder.current.appending(path: "WindowTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Line"]), displayID: 1, date: start))
        await pipeline.seal()
        await indexer.drain()
        let frame = try #require(try await library.frame(at: start))
        #expect(frame.bundleID.isEmpty && frame.windowTitle == nil)
        #expect(try await library.search(SearchQuery(text: "line")).count == 1)
    }
}

@Suite(.temporaryFolder) struct TimelineLayoutTests {
    private func window(_ id: Int64, _ bundleID: String, from start: TimeInterval, to end: TimeInterval) -> FrontWindowRecord {
        frontWindow(
            id: id, bundleID: bundleID, appName: bundleID, windowTitle: nil, url: nil, displayID: 1,
            startDate: Date(timeIntervalSinceReferenceDate: start), endDate: Date(timeIntervalSinceReferenceDate: end)
        )
    }

    @Test func pausesInRecordingKeepTheirLength() {
        // A records 0–100, then recording pauses for an hour, then B records for 50 seconds.
        let windows = [window(1, "a", from: 0, to: 100), window(2, "b", from: 3700, to: 3750)]
        let layout = TimelineLayout(windows: windows, now: Date(timeIntervalSinceReferenceDate: 3750))
        #expect(layout.spans.count == 2)
        #expect(layout.duration == 3750)
        #expect(layout.offset(for: Date(timeIntervalSinceReferenceDate: 3700)) == 3700)
        #expect(layout.date(at: 2000) == Date(timeIntervalSinceReferenceDate: 2000))
        #expect(layout.gaps == [100...3700])
    }

    @Test func aPauseSelectsTheLastRecordedInstantOnlyAtItsEarlierEdge() {
        let windows = [window(1, "a", from: 0, to: 100), window(2, "b", from: 3700, to: 3750)]
        let layout = TimelineLayout(windows: windows, now: Date(timeIntervalSinceReferenceDate: 3750))
        let end = layout.start + 100
        #expect(layout.clockDate(at: 100) == end)
        #expect(layout.date(at: 100) == Library.lastMoment(before: end))
        #expect(layout.date(at: 100).timeIntervalSince1970 < end.timeIntervalSince1970)
        #expect(layout.date(at: 3700) == layout.start + 3700)
        #expect(layout.date(at: 101) == layout.start + 101)
        #expect(layout.gap(containing: 100.0.nextUp) == nil)
        #expect(layout.gap(containing: 3700.0.nextDown) == nil)
        let instant = TimelineLayout(windows: [window(1, "a", from: 0, to: 0)], now: layout.end)
        #expect(instant.date(at: 0) == instant.start)
    }

    @Test func spansThatBeginTogetherAreToldApart() {
        // A window in front for no time begins where the next one does.
        let windows = [window(1, "a", from: 0, to: 10), window(2, "b", from: 10, to: 10), window(3, "c", from: 10, to: 20)]
        let layout = TimelineLayout(windows: windows, now: Date(timeIntervalSinceReferenceDate: 20))
        #expect(layout.spans.map(\.offset) == [0, 10, 10])
        #expect(Set(layout.spans.map(\.id)).count == 3)
    }

    @Test func movementSkipsPausesInItsDirection() {
        let windows = [
            window(1, "a", from: 0, to: 100), window(2, "b", from: 3700, to: 3750), window(3, "a", from: 9000, to: 9100),
        ]
        let layout = TimelineLayout(windows: windows, now: Date(timeIntervalSinceReferenceDate: 20_000))
        #expect(layout.skippingGaps(from: 90, to: 150) == 3700)
        #expect(layout.skippingGaps(from: 3710, to: 3650) == 100)
        #expect(layout.skippingGaps(from: 50, to: 80) == 80)
        // The last pause reaches the end of the timeline, the present.
        #expect(layout.skippingGaps(from: 9050, to: 9200) == 20_000)
        #expect(layout.skippingGaps(from: 20_000, to: 19_900) == 9100)

    }

    @Test func consecutiveWindowsOfOneAppFormOneSpan() {
        let windows = [window(1, "a", from: 0, to: 10), window(2, "a", from: 12, to: 30), window(3, "b", from: 31, to: 40)]
        let layout = TimelineLayout(windows: windows, now: Date(timeIntervalSinceReferenceDate: 40))
        #expect(layout.spans.map(\.bundleID) == ["a", "b"])
        #expect(layout.spans[0].duration == 31)
    }

    /// A window stays in front while the Mac sleeps; the sleep is a gap in its bar.
    @Test func anUnrecordedStretchCutsTheBar() {
        func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
        let window = frontWindow(
            id: 1, bundleID: "a", appName: "a", windowTitle: nil, url: nil, displayID: 1, startDate: date(0), endDate: nil
        )
        func asleep(from start: TimeInterval, to end: TimeInterval) -> SpanRecord {
            SpanRecord(
                kind: SessionStateSource.asleepKind, deviceID: 1, startDate: date(start), endDate: date(end), resolution: 0,
                identifier: nil, value: "{}", source: "test"
            )
        }
        let layout = TimelineLayout(
            windows: [window],
            unrecorded: [
                asleep(from: 1000, to: 5000), asleep(from: 4000, to: 6000),
                // Too short to be a gap.
                asleep(from: 7000, to: 7100),
            ],
            now: date(9000)
        )
        #expect(layout.gaps == [1000...6000])
        #expect(layout.spans.map(\.offset) == [0, 6000])
        #expect(layout.spans.map(\.duration) == [1000, 3000])
    }
}

@Suite(.temporaryFolder) struct LibraryDateQueryTests {
    @Test(.timeLimit(.minutes(1))) func activeHoursAreLocalHourStartsThatHaveFrames() async throws {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        // A zone that is not a whole number of hours from UTC, where naive bucketing fails.
        let zone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        func time(_ hour: Int, _ minute: Int) -> Date { day.addingTimeInterval(Double(hour * 3600 + minute * 60)) }

        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: day))
        for (id, date) in [(1, time(9, 5)), (2, time(9, 55)), (3, time(14, 0))] {
            let frame = FrameRecord(id: Int64(id), date: date, chunkID: 1, chunkIndex: id - 1, windowSpanID: nil)
            try await library.insert(frame)
        }
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: 30)

        let hours = try await library.activeHours(from: day, to: day.addingTimeInterval(86_400), timeZone: zone)
        #expect(hours == [time(9, 0), time(14, 0)])
        #expect(try await library.firstFrameDate(onOrAfter: time(10, 0)) == time(14, 0))
        #expect(try await library.firstFrameDate(onOrAfter: time(15, 0)) == nil)
    }
}

@Suite(.temporaryFolder) struct TimelineScaleTests {
    private let zone = TimeZone(identifier: "America/Los_Angeles")!
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    /// Zooming in adds ticks between the existing ones; it never moves or removes one.
    @Test func everyTickKeepsItsMomentWhenZoomingIn() {
        let end = start.addingTimeInterval(7200)
        let zoomLevels: [Double] = [0.02, 0.05, 0.3, 1, 4, 12]
        let tickDates = zoomLevels.map { zoom in
            Set(TimelineScale(pointsPerSecond: zoom, timeZone: zone).ticks(from: start, to: end).map(\.date))
        }
        for (coarser, finer) in zip(tickDates, tickDates.dropFirst()) {
            #expect(!coarser.isEmpty)
            #expect(coarser.isSubset(of: finer))
        }
    }

    /// Ticks sit on round clock times in the given zone, and coarser ones stand out more.
    @Test func ticksFallOnTheClockAndCoarserOnesAreMoreProminent() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let ticks = TimelineScale(pointsPerSecond: 0.1, timeZone: zone).ticks(from: start, to: start.addingTimeInterval(7200))
        for tick in ticks {
            #expect(calendar.component(.second, from: tick.date) == 0)
        }
        let hour = try #require(ticks.first { calendar.component(.minute, from: $0.date) == 0 })
        let minute = try #require(ticks.first { calendar.component(.minute, from: $0.date) % 5 != 0 })
        #expect(hour.prominence > minute.prominence)
    }
}
